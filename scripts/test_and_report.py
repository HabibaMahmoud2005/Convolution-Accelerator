#!/usr/bin/env python3
"""
test_and_report.py - Unified, user-friendly CLI for conv_accel (CMPG307 VLSI).

Supports both Base and Overlapped (--overlapped) builds:
  - unit       : Run all 11 unit & subsystem testbenches
  - rtl        : Run full-chip RTL + protocol monitor (default: tests/public)
  - gls        : Run zero-delay Gate-Level Simulation on final*/nl/conv_accel.nl.v
  - metrics    : Print official CMPG307 PPA scorecard + full signoff report
  - package    : Package a LibreLane run's final/ per Dec 13 FAQ (strip + gzip)
  - check-sub  : Audit repository against project.pdf & FAQ submission rules
  - all        : Run unit + rtl + metrics in one shot

Every test/metrics command prints a clean color table and saves a Markdown report
inside results/.
"""
import argparse
import glob
import gzip
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
RESULTS_DIR = os.path.join(REPO, "results")

GREEN  = "\033[92m"
RED    = "\033[91m"
YELLOW = "\033[93m"
CYAN   = "\033[96m"
BOLD   = "\033[1m"
DIM    = "\033[2m"
RESET  = "\033[0m"

FORBIDDEN_CONFIG_KEYS = {
    "PNR_SDC_FILE",
    "SIGNOFF_SDC_FILE",
    "IO_DELAY_CONSTRAINT",
    "CLOCK_UNCERTAINTY_CONSTRAINT",
    "CLOCK_TRANSITION_CONSTRAINT",
    "TIME_DERATING_CONSTRAINT",
    "OUTPUT_CAP_LOAD",
    "SYNTH_DRIVING_CELL",
    "SYNTH_CLK_DRIVING_CELL",
}

EXCLUDED_FINAL_DIRS = {"odb", "mag", "mag_gds", "klayout_gds"}


def find_iverilog():
    """Prefer /usr/bin/iverilog (12.0 per FAQ Dec 14) over nix-shell 13.x."""
    iv = "/usr/bin/iverilog" if os.path.isfile("/usr/bin/iverilog") else shutil.which("iverilog")
    vvp = "/usr/bin/vvp" if os.path.isfile("/usr/bin/vvp") else shutil.which("vvp")
    if not iv or not vvp:
        sys.exit("ERROR: iverilog/vvp not found in PATH or /usr/bin.")
    ver = ""
    try:
        out = subprocess.run([iv, "-V"], capture_output=True, text=True).stdout
        ver = out.splitlines()[0].strip() if out else ""
    except Exception:
        pass
    return iv, vvp, ver


def find_pdk():
    if os.environ.get("PDK") and os.path.isdir(os.environ["PDK"]):
        return os.environ["PDK"]
    cands = sorted(glob.glob(os.path.expanduser("~/.ciel/ciel/sky130/versions/*/sky130A")))
    return cands[-1] if cands else None


def variant_paths(overlapped):
    if overlapped:
        return {
            "label": "OVERLAPPED",
            "files_f": os.path.join(REPO, "rtl", "files_overlapped.f"),
            "config": os.path.join(REPO, "config", "config_overlapped.json"),
            "final": os.path.join(REPO, "final_overlapped"),
            "suffix": "_overlapped",
        }
    return {
        "label": "BASE",
        "files_f": os.path.join(REPO, "rtl", "files.f"),
        "config": os.path.join(REPO, "config", "config.json"),
        "final": os.path.join(REPO, "final"),
        "suffix": "",
    }


def find_latest_final(run_dir=None, overlapped=False):
    vp = variant_paths(overlapped)
    if run_dir:
        cand = os.path.join(run_dir, "final") if os.path.isdir(os.path.join(run_dir, "final")) else run_dir
        if os.path.isfile(os.path.join(cand, "metrics.json")):
            return cand
    if os.path.isfile(os.path.join(vp["final"], "metrics.json")):
        return vp["final"]
    runs = sorted(glob.glob(os.path.join(REPO, "config", "runs", "RUN_*", "final")))
    return runs[-1] if runs else None


def prepare_sram_models(tmpdir, iv_ver=""):
    """Locate PDK SRAM Verilog models (and patch declaration order only if Icarus 13 is used)."""
    pdk = find_pdk()
    names = [
        "sky130_sram_1kbyte_1rw1r_32x256_8.v",
        "sky130_sram_2kbyte_1rw1r_32x512_8.v",
    ]
    out_paths = []
    need_patch = ("version 13" in iv_ver)
    for name in names:
        src = None
        if pdk:
            p = os.path.join(pdk, "libs.ref", "sky130_sram_macros", "verilog", name)
            if os.path.isfile(p):
                src = p
        if not src:
            cands = glob.glob(os.path.expanduser(f"~/.gemini/antigravity/brain/*/scratch/{name}"))
            if cands:
                src = cands[-1]
        if not src:
            sys.exit(f"ERROR: Could not locate {name}. Set PDK=/path/to/sky130A.")
        if not need_patch:
            out_paths.append(src)
            continue
        with open(src, "r") as f:
            txt = f.read()
        m = re.search(r"^\s*reg\s+\[DATA_WIDTH-1:0\]\s+mem\s+\[0:RAM_DEPTH-1\];\s*$", txt, re.M)
        if m and "mem[addr0_reg]" in txt[:m.start()]:
            mem_decl = m.group(0)
            txt = txt[:m.start()] + txt[m.end():]
            txt = txt.replace("always @(posedge clk0)", mem_decl + "\n\n  always @(posedge clk0)", 1)
        dst = os.path.join(tmpdir, name)
        with open(dst, "w") as f:
            f.write(txt)
        out_paths.append(dst)
    return out_paths


def get_clock_period_ns(overlapped=False):
    cfg_path = variant_paths(overlapped)["config"]
    if not os.path.isfile(cfg_path):
        cfg_path = os.path.join(REPO, "config", "config.json")
    if os.path.isfile(cfg_path):
        try:
            with open(cfg_path) as f:
                return float(json.load(f).get("CLOCK_PERIOD", 24.0))
        except Exception:
            pass
    return 24.0


def parse_check_output(text):
    rows = []
    for line in text.splitlines():
        m = re.match(
            r"^(\S+)\s+job\s+(\d+)\s+\(N=(\d+)\s+K=(\d+)\s+M=(\d+)\s+s=(\d+)\):\s+(PASS|FAIL)(?:,\s+(\d+)\s+cycles)?(.*)$",
            line.strip(),
        )
        if m:
            rows.append({
                "test": os.path.basename(m.group(1)),
                "job": int(m.group(2)),
                "N": int(m.group(3)),
                "K": int(m.group(4)),
                "M": int(m.group(5)),
                "s": int(m.group(6)),
                "status": m.group(7),
                "cycles": int(m.group(8)) if m.group(8) else None,
                "extra": m.group(9).strip(),
            })
    return rows


def save_result_file(filename, content):
    os.makedirs(RESULTS_DIR, exist_ok=True)
    path = os.path.join(RESULTS_DIR, filename) if not os.path.isabs(filename) else filename
    with open(path, "w") as f:
        f.write(content)
    print(f"{GREEN}{BOLD}Saved report:{RESET} {os.path.relpath(path, REPO)}")


def format_test_markdown(title, rows, clk_ns, mon_errs=None, elapsed=0.0, iv_ver=""):
    passed = sum(1 for r in rows if r["status"] == "PASS")
    total_cyc = sum(r["cycles"] or 0 for r in rows)
    lines = [
        f"# {title}",
        "",
        f"- **Simulator**: `{iv_ver or 'iverilog'}`",
        f"- **Clock**: `{clk_ns:.2f} ns` (`{1000.0/clk_ns:.2f} MHz`)",
        f"- **Result**: **{passed}/{len(rows)} jobs PASSED**",
        f"- **Total Cycles**: `{total_cyc:,}` (`{total_cyc * clk_ns / 1000.0:.2f} µs`)",
    ]
    if mon_errs is not None:
        lines.append(f"- **Protocol Monitor Errors**: `{mon_errs}`")
    lines.extend([
        f"- **Wall Time**: `{elapsed:.1f}s`",
        "",
        "| Test | Job | N | K | M | s | Cycles | Time (µs) | Result |",
        "| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |",
    ])
    for r in rows:
        cyc = r["cycles"]
        cyc_s = f"`{cyc:,}`" if cyc is not None else "—"
        t_us = f"`{cyc * clk_ns / 1000.0:.2f}`" if cyc is not None else "—"
        lines.append(
            f"| `{r['test']}` | {r['job']} | {r['N']} | {r['K']} | {r['M']} | {r['s']} | {cyc_s} | {t_us} | **{r['status']}** |"
        )
    lines.append("")
    return "\n".join(lines)


def print_test_table(title, rows, clk_ns, mon_errs=None, elapsed=0.0, iv_ver=""):
    print(f"\n{BOLD}{CYAN}=== {title} ==={RESET}")
    print(f"{DIM}Simulator: {iv_ver} | Nominal Clock: {clk_ns:.2f} ns ({1000.0/clk_ns:.2f} MHz){RESET}")
    hdr = f"{'Test':<18} {'Job':>3} {'N':>3} {'K':>3} {'M':>4} {'s':>3} {'Cycles':>9} {'Time (µs)':>11} {'Result':>8}"
    print(BOLD + hdr + RESET)
    print("-" * len(hdr))
    passed = 0
    total_cyc = 0
    p6_cyc = 0
    for r in rows:
        ok = r["status"] == "PASS"
        if ok:
            passed += 1
        cyc = r["cycles"]
        if cyc is not None:
            total_cyc += cyc
            if r["test"] == "p6":
                p6_cyc += cyc
            t_us = f"{cyc * clk_ns / 1000.0:10.2f}"
            cyc_s = f"{cyc:9d}"
        else:
            t_us = f"{'-':>10}"
            cyc_s = f"{'-':>9}"
        col = GREEN if ok else RED
        print(f"{r['test']:<18} {r['job']:>3} {r['N']:>3} {r['K']:>3} {r['M']:>4} {r['s']:>3} {cyc_s} {t_us}  {col}{BOLD}{r['status']:>6}{RESET}")
    print("-" * len(hdr))
    mon_txt = f" | Monitor errors: {GREEN if mon_errs == 0 else RED}{mon_errs}{RESET}" if mon_errs is not None else ""
    p6_txt = f" | Ref (p6): {CYAN}{p6_cyc:,} cyc{RESET}" if p6_cyc else ""
    all_ok = (passed == len(rows)) and (mon_errs in (None, 0))
    scol = GREEN if all_ok else RED
    print(
        f"{BOLD}Summary:{RESET} {scol}{passed}/{len(rows)} jobs PASSED{RESET}"
        f" | Total: {total_cyc:,} cyc ({total_cyc * clk_ns / 1000.0:.2f} µs)"
        f"{p6_txt}{mon_txt} | Wall: {elapsed:.1f}s\n"
    )
    return all_ok


def run_full_sim(mode, folders, overlapped=False):
    t0 = time.time()
    iv, vvp, iv_ver = find_iverilog()
    vp = variant_paths(overlapped)
    clk_ns = get_clock_period_ns(overlapped)
    if not folders:
        folders = ["tests/public"]

    in_files = []
    for fld in folders:
        p = fld if os.path.isabs(fld) else os.path.join(REPO, fld)
        if os.path.isfile(p):
            in_files.append(p)
        elif os.path.isfile(p + ".in"):
            in_files.append(p + ".in")
        else:
            in_files.extend(sorted(glob.glob(os.path.join(p, "*.in"))))
    if not in_files:
        sys.exit(f"ERROR: No .in files found in {folders}")

    with tempfile.TemporaryDirectory() as tmp:
        srams = prepare_sram_models(tmp, iv_ver)
        sim_bin = os.path.join(tmp, f"sim_{mode}.vvp")
        if mode == "rtl":
            if not os.path.isfile(vp["files_f"]):
                sys.exit(f"ERROR: File list not found: {os.path.relpath(vp['files_f'], REPO)}")
            cmd = [
                iv, "-g2005", "-s", "tb_conv_accel", "-s", "tb_top_monitor",
                "-o", sim_bin,
                "-c", vp["files_f"],
                os.path.join(REPO, "tb", "tb_conv_accel.v"),
                os.path.join(REPO, "tb", "tb_top_monitor.v"),
                *srams,
            ]
        else:
            final_dir = find_latest_final(overlapped=overlapped)
            if not final_dir:
                sys.exit(f"ERROR: No {os.path.relpath(vp['final'], REPO)}/ directory found. Run LibreLane first.")
            nl = os.path.join(final_dir, "nl", "conv_accel.nl.v")
            pdk = find_pdk()
            if not pdk:
                sys.exit("ERROR: PDK not found for sky130_fd_sc_hd standard cell models.")
            prim = os.path.join(pdk, "libs.ref", "sky130_fd_sc_hd", "verilog", "primitives.v")
            cells = os.path.join(pdk, "libs.ref", "sky130_fd_sc_hd", "verilog", "sky130_fd_sc_hd.v")
            print(f"{DIM}Compiling GLS netlist: {os.path.relpath(nl, REPO)}{RESET}")
            cmd = [
                iv, "-g2012", "-DFUNCTIONAL", "-DUNIT_DELAY=#1",
                "-s", "tb_conv_accel", "-o", sim_bin,
                os.path.join(REPO, "tb", "tb_conv_accel.v"),
                nl, prim, cells, *srams,
            ]
        subprocess.run(cmd, cwd=REPO, check=True)

        mon_errs = 0 if mode == "rtl" else None
        for idx, inf in enumerate(in_files, 1):
            base = os.path.relpath(inf, REPO)[:-3]
            print(f"{DIM}  [{idx}/{len(in_files)}] Running {base}...{RESET}", end="\r", flush=True)
            p = subprocess.run([vvp, "-n", sim_bin, f"+test={base}"], cwd=REPO, capture_output=True, text=True)
            if p.returncode != 0:
                print()
                print(p.stdout[-1000:], p.stderr[-1000:])
                sys.exit(p.returncode)
            if mode == "rtl":
                for line in p.stdout.splitlines():
                    if "[MON] ERROR" in line:
                        mon_errs += 1
                        print(f"\n{RED}{line}{RESET}")
        print(" " * 60, end="\r", flush=True)

        chk = subprocess.run(
            ["python3", os.path.join(REPO, "scripts", "check.py"), *[f[:-3] for f in in_files]],
            cwd=REPO, capture_output=True, text=True,
        )
        rows = parse_check_output(chk.stdout)
        iface_errs = [l for l in chk.stdout.splitlines() if "interface error" in l]
        for l in iface_errs:
            print(f"{RED}{l}{RESET}")
        elapsed = time.time() - t0
        title = f"{mode.upper()} Full-Chip Verification ({vp['label']})"
        ok = print_test_table(title, rows, clk_ns, mon_errs=mon_errs, elapsed=elapsed, iv_ver=iv_ver)
        ok = ok and (chk.returncode == 0) and (len(iface_errs) == 0)
        out_md = f"{mode}{vp['suffix']}_tests.md"
        save_result_file(out_md, format_test_markdown(title, rows, clk_ns, mon_errs=mon_errs, elapsed=elapsed, iv_ver=iv_ver))
        if not ok:
            print(chk.stdout)
            sys.exit(1)


def run_unit_tests():
    t0 = time.time()
    iv, vvp, iv_ver = find_iverilog()
    with tempfile.TemporaryDirectory() as tmp:
        sram1, sram2 = prepare_sram_models(tmp, iv_ver)
        cg = "rtl/clk_gate.v"
        fa = "rtl/fast_arith.v"
        suite = [
            ("tb_pe",              ["tb/tb_pe.v", cg, fa, "rtl/pe.v"]),
            ("tb_systolic_array",  ["tb/tb_systolic_array.v", cg, fa, "rtl/pe.v", "rtl/systolic_array.v"]),
            ("tb_input_loader",    ["tb/tb_input_loader.v", "rtl/input_loader.v"]),
            ("tb_input_srams",     ["tb/tb_input_srams.v", sram1, sram2, cg, "rtl/kernel_sram.v", "rtl/image_sram.v"]),
            ("tb_image_reader",    ["tb/tb_image_reader.v", "rtl/image_reader.v"]),
            ("tb_feeders",         ["tb/tb_feeders.v", sram1, cg, "rtl/kernel_sram.v", "rtl/row_feeder.v", "rtl/kernel_gate.v", "rtl/kernel_feeder.v"]),
            ("tb_input_to_array",  ["tb/tb_input_to_array.v", sram1, sram2, cg, fa, "rtl/input_loader.v", "rtl/kernel_sram.v", "rtl/image_sram.v", "rtl/image_reader.v", "rtl/row_feeder.v", "rtl/kernel_gate.v", "rtl/kernel_feeder.v", "rtl/pe.v", "rtl/systolic_array.v"]),
            ("tb_scaler",          ["tb/tb_scaler.v", cg, fa, "rtl/scaler.v"]),
            ("tb_output_stage",    ["tb/tb_output_stage.v", cg, fa, "rtl/mux_director.v", "rtl/scaler.v", "rtl/shifter.v", "rtl/output_stage.v"]),
            ("tb_output_sram",     ["tb/tb_output_sram.v", sram1, cg, "rtl/output_sram.v"]),
            ("tb_output_streamer", ["tb/tb_output_streamer.v", sram1, cg, "rtl/output_sram.v", "rtl/output_streamer.v"]),
        ]
        print(f"\n{BOLD}{CYAN}=== Unit & Subsystem Testbenches ({len(suite)} suites) ==={RESET}")
        print(f"{DIM}Simulator: {iv_ver}{RESET}")
        print(f"{BOLD}{'Testbench':<22} {'Time':>7} {'Status':>8}  Details{RESET}")
        print("-" * 78)
        all_ok = True
        unit_rows = []
        for name, files in suite:
            if not os.path.isfile(os.path.join(REPO, files[0])):
                continue
            st = time.time()
            vvp_bin = os.path.join(tmp, name + ".vvp")
            # These two load whole 64-row images straight into image_sram, without the controller's
            # ring-buffer grant, so they test the two-macro (4 KB) wrapper of the OVERLAPPED build.
            defs = ["-DOVERLAPPED"] if name in ("tb_input_srams", "tb_input_to_array") else []
            c = subprocess.run([iv, "-g2005", *defs, "-o", vvp_bin, *files], cwd=REPO, capture_output=True, text=True)
            if c.returncode != 0:
                dt = time.time() - st
                err_msg = c.stderr.strip().splitlines()[-1] if c.stderr.strip() else "compile error"
                print(f"{name:<22} {dt:>6.2f}s  {RED}{BOLD}COMPILE{RESET}  {err_msg}")
                unit_rows.append((name, dt, "FAIL", err_msg))
                all_ok = False
                continue
            r = subprocess.run([vvp, "-n", vvp_bin], cwd=tmp, capture_output=True, text=True)
            dt = time.time() - st
            lines = [l for l in r.stdout.splitlines() if "Reading " not in l and "Writing " not in l and l.strip()]
            passed = (
                r.returncode == 0
                and any(re.search(r"\bPASS(ED)?\b", l, re.I) for l in lines)
                and not any(re.search(r"\bFAIL(ED)?\b", l, re.I) for l in lines)
            )
            summary = next((l for l in reversed(lines) if re.search(r"\b(PASS(ED)?|FAIL(ED)?)\b", l, re.I)), lines[-1] if lines else "")
            col = GREEN if passed else RED
            status = "PASS" if passed else "FAIL"
            print(f"{name:<22} {dt:>6.2f}s  {col}{BOLD}{status:>6}{RESET}  {summary}")
            unit_rows.append((name, dt, status, summary))
            if not passed:
                all_ok = False
        wall = time.time() - t0
        passed_cnt = sum(1 for x in unit_rows if x[2] == "PASS")
        scol = GREEN if all_ok else RED
        print("-" * 78)
        print(f"{BOLD}Summary:{RESET} {scol}{passed_cnt}/{len(unit_rows)} testbenches PASSED{RESET} | Wall: {wall:.1f}s\n")

        md_lines = [
            "# Unit & Subsystem Testbenches",
            "",
            f"- **Simulator**: `{iv_ver}`",
            f"- **Result**: **{passed_cnt}/{len(unit_rows)} testbenches PASSED**",
            f"- **Wall Time**: `{wall:.1f}s`",
            "",
            "| Testbench | Time | Status | Details |",
            "| :--- | ---: | :---: | :--- |",
        ]
        for nm, dt, st_s, sm in unit_rows:
            md_lines.append(f"| `{nm}` | `{dt:.2f}s` | **{st_s}** | {sm} |")
        md_lines.append("")
        save_result_file("unit_tests.md", "\n".join(md_lines))
        if not all_ok:
            sys.exit(1)


def build_metrics_report(final_dir, overlapped=False):
    with open(os.path.join(final_dir, "metrics.json")) as f:
        m = json.load(f)
    vp = variant_paths(overlapped)
    clk_ns = get_clock_period_ns(overlapped)
    f_clk = 1000.0 / clk_ns

    die_um2  = m.get("design__die__area", 0)
    core_um2 = m.get("design__core__area", 0)
    std_um2  = m.get("design__instance__area__stdcell", 0)
    mac_um2  = m.get("design__instance__area__macros", 0)
    ppa_area_mm2 = (std_um2 + mac_um2) / 1e6
    util_all = m.get("design__instance__utilization", 0) * 100.0
    util_std = m.get("design__instance__utilization__stdcell", 0) * 100.0
    n_std    = m.get("design__instance__count__stdcell", 0)
    n_seq    = m.get("design__instance__count__class:sequential_cell", 0)
    n_mac    = m.get("design__instance__count__macros", 0)

    ws_setup    = m.get("timing__setup__ws", 0)
    ws_setup_tt = m.get("timing__setup__ws__corner:nom_tt_025C_1v80", 0)
    ws_hold     = m.get("timing__hold__ws", 0)
    t_eff_tt    = clk_ns - ws_setup_tt   # Official CMPG307 PPA clock period
    t_min_wc    = clk_ns - ws_setup
    fmax_tt     = 1000.0 / t_eff_tt if t_eff_tt > 0 else 0
    fmax_wc     = 1000.0 / t_min_wc if t_min_wc > 0 else 0

    p_tot_w  = m.get("power__total", 0)
    p_tot    = p_tot_w * 1e3
    p_int    = m.get("power__internal__total", 0) * 1e3
    p_sw     = m.get("power__switching__total", 0) * 1e3
    p_leak   = m.get("power__leakage__total", 0) * 1e6
    ir_mv    = m.get("design_powergrid__drop__worst", 0) * 1e3
    vpwr_min = m.get("design_powergrid__voltage__worst__net:VPWR", 1.8)

    r_drc   = m.get("route__drc_errors", -1)
    k_drc   = m.get("klayout__drc_error__count", -1)
    m_drc   = m.get("magic__drc_error__count", -1)
    lvs_err = m.get("design__lvs_error__count", -1)
    ant_net = m.get("antenna__violating__nets", -1)
    ant_pin = m.get("antenna__violating__pins", -1)
    xor_err = m.get("design__xor_difference__count", 0)
    slew_v  = m.get("design__max_slew_violation__count", 0)
    cap_v   = m.get("design__max_cap_violation__count", 0)
    wl_m    = m.get("route__wirelength", 0) / 1e6

    # Check public test outputs (especially reference workload p6)
    pub_rows = []
    pub_files = sorted(glob.glob(os.path.join(REPO, "tests", "public", "p*.in")))
    if pub_files and all(os.path.isfile(f[:-3] + ".out") for f in pub_files):
        chk = subprocess.run(
            ["python3", os.path.join(REPO, "scripts", "check.py"), *[f[:-3] for f in pub_files]],
            cwd=REPO, capture_output=True, text=True,
        )
        pub_rows = parse_check_output(chk.stdout)

    p6_rows = [r for r in pub_rows if r["test"] == "p6" and r["cycles"] is not None]
    p6_cyc = sum(r["cycles"] for r in p6_rows)
    p6_time_ms = (p6_cyc * t_eff_tt) / 1e6 if p6_cyc else 0.0
    p6_energy_uj = p_tot * p6_time_ms if p6_cyc else 0.0  # mW * ms = uJ

    run_label = os.path.relpath(final_dir, REPO)

    # Pretty terminal summary
    print(f"\n{BOLD}{CYAN}=== CMPG307 Official PPA Scorecard ({vp['label']} — {run_label}) ==={RESET}")
    print(f"  {BOLD}Effective Clock (typical){RESET} : {t_eff_tt:.3f} ns ({fmax_tt:.2f} MHz)  "
          f"{DIM}[CLOCK_PERIOD {clk_ns:.2f} - slack {ws_setup_tt:+.3f} ns]{RESET}")
    print(f"  {BOLD}PPA Area (stdcell+macros){RESET} : {ppa_area_mm2:.4f} mm²  "
          f"{DIM}[stdcell {std_um2/1e6:.4f} + macros {mac_um2/1e6:.4f}; die {die_um2/1e6:.3f} mm²]{RESET}")
    print(f"  {BOLD}Total Power (typical)    {RESET} : {p_tot:.2f} mW  "
          f"{DIM}[int {p_int:.2f} | sw {p_sw:.2f} | leak {p_leak:.1f} µW]{RESET}")
    if p6_cyc:
        print(f"  {BOLD}Ref Workload (p6) Time   {RESET} : {GREEN}{p6_time_ms:.4f} ms{RESET}  "
              f"{DIM}[{p6_cyc:,} cycles × {t_eff_tt:.3f} ns]{RESET}")
        print(f"  {BOLD}Ref Workload (p6) Energy {RESET} : {GREEN}{p6_energy_uj:.3f} µJ{RESET}  "
              f"{DIM}[{p_tot:.2f} mW × {p6_time_ms:.4f} ms]{RESET}")
    else:
        print(f"  {YELLOW}Ref Workload (p6)        : Run 'make rtl' first to populate p6 cycle counts.{RESET}")

    def badge(ok, txt):
        return f"{GREEN}{BOLD}{txt}{RESET}" if ok else f"{RED}{BOLD}{txt}{RESET}"

    print(f"  {BOLD}Signoff Checks           {RESET} : "
          f"RouteDRC={badge(r_drc==0, str(r_drc))} | "
          f"KLayoutDRC={badge(k_drc==0, str(k_drc))} | "
          f"LVS={badge(lvs_err==0, str(lvs_err))} | "
          f"Antenna={badge(ant_net==0 and ant_pin==0, f'{ant_net}/{ant_pin}')} | "
          f"XOR={badge(xor_err==0, str(xor_err))}")
    print(f"  {BOLD}Extra Info               {RESET} : "
          f"FFs={n_seq:,} | Stdcells={n_std:,} ({util_std:.1f}% util) | "
          f"MaxSlewVio={slew_v} | MaxCapVio={cap_v}\n")

    md = [
        f"# Convolution Accelerator (`conv_accel`) — {vp['label']} PPA & Signoff Metrics",
        "",
        f"**Source run**: `{run_label}` (PDK: `sky130A`, Flow: LibreLane 3.0.14)",
        "",
        "---",
        "",
        "## 1. Official CMPG307 PPA Scorecard (Typical Corner `nom_tt_025C_1v80`)",
        "",
        "| Grading Axis | Value | Formula / Notes |",
        "| :--- | ---: | :--- |",
        f"| **Effective Clock Period** | **`{t_eff_tt:.3f} ns`** (`{fmax_tt:.2f} MHz`) | `CLOCK_PERIOD ({clk_ns:.2f}) - ws_tt ({ws_setup_tt:+.3f})` |",
        f"| **PPA Area** | **`{ppa_area_mm2:.4f} mm²`** | `stdcell ({std_um2/1e6:.4f}) + macros ({mac_um2/1e6:.4f})` *(die area excluded)* |",
        f"| **Total Power** | **`{p_tot:.2f} mW`** | `power__total = {p_tot_w:.6f} W` |",
        f"| **Reference Workload (`p6`) Cycles** | **`{p6_cyc:,}`** | `N=64, K=3` + `N=64, K=16` |",
        f"| **Reference Workload (`p6`) Time** | **`{p6_time_ms:.4f} ms`** | `cycles × effective_clock_period` |",
        f"| **Reference Workload (`p6`) Energy** | **`{p6_energy_uj:.3f} µJ`** | `power × time` |",
        "",
        "---",
        "",
        "## 2. Area, Resources & Timing Details",
        "",
        "| Metric | Value | Notes |",
        "| :--- | ---: | :--- |",
        f"| **Die Area** | `{die_um2/1e6:.3f} mm²` (`{die_um2:,.0f} µm²`) | |",
        f"| **Core Area** | `{core_um2/1e6:.3f} mm²` (`{core_um2:,.0f} µm²`) | |",
        f"| **Standard-Cell Area** | `{std_um2/1e6:.4f} mm²` (`{std_um2:,.0f} µm²`) | `{util_std:.1f}%` stdcell util (`{n_std:,}` cells) |",
        f"| **SRAM Macro Area** | `{mac_um2/1e6:.4f} mm²` (`{mac_um2:,.0f} µm²`) | `{n_mac}` OpenRAM macros (6 KB ≤ 8 KB) |",
        f"| **Sequential Cells (FFs)** | `{n_seq:,}` | Post-PnR register count |",
        f"| **Total Wirelength** | `{wl_m:.3f} m` (`{m.get('route__wirelength', 0):,} µm`) | |",
        f"| **Worst-Corner Setup Slack** | `{ws_setup:+.3f} ns` | $T_{{\\min}}$ = `{t_min_wc:.2f} ns` ($F_{{\\max}}$ = `{fmax_wc:.2f} MHz`) |",
        f"| **Worst-Corner Hold Slack** | `{ws_hold:+.3f} ns` | Setup/Hold vio: `{m.get('timing__setup_vio__count', 0)} / {m.get('timing__hold_vio__count', 0)}` |",
        f"| **Max Slew / Max Cap Warnings** | `{slew_v}` / `{cap_v}` | |",
        f"| **Worst IR Drop (`VPWR`)** | `{ir_mv:.3f} mV` | Min rail = `{vpwr_min:.4f} V` |",
        "",
        "---",
        "",
        "## 3. Physical Verification (Signoff)",
        "",
        "| Check | Result | Count |",
        "| :--- | :---: | ---: |",
        f"| **Detailed Route DRC** | {'PASS' if r_drc == 0 else 'FAIL'} | `{r_drc}` |",
        f"| **KLayout DRC** | {'PASS' if k_drc == 0 else 'FAIL'} | `{k_drc}` |",
        f"| **Magic DRC** | {'PASS' if m_drc == 0 else 'Note*'} | `{m_drc:,}` |",
        f"| **Netgen LVS** | {'PASS' if lvs_err == 0 else 'FAIL'} | `{lvs_err}` |",
        f"| **Antenna Check** | {'PASS' if (ant_net == 0 and ant_pin == 0) else 'FAIL'} | `{ant_net}` nets / `{ant_pin}` pins |",
        f"| **GDS XOR** | {'PASS' if xor_err == 0 else 'FAIL'} | `{xor_err}` |",
        "",
    ]

    if pub_rows:
        md.extend([
            "---",
            "",
            f"## 4. Public Benchmark Breakdown (Effective Clock `{t_eff_tt:.3f} ns`, Power `{p_tot:.2f} mW`)",
            "",
            "| Test | Job (`N, K, M, s`) | Cycles | Time (µs) | Energy (nJ) | Status |",
            "| :--- | :--- | ---: | ---: | ---: | :---: |",
        ])
        tot_cyc = 0
        for r in pub_rows:
            c = r["cycles"] or 0
            tot_cyc += c
            t_us = c * t_eff_tt / 1000.0
            e_nj = p_tot * t_us
            md.append(
                f"| `{r['test']}` | Job {r['job']} (`N={r['N']}, K={r['K']}, M={r['M']}, s={r['s']}`) "
                f"| `{c:,}` | `{t_us:.2f}` | `{e_nj:.1f}` | **{r['status']}** |"
            )
        tot_us = tot_cyc * t_eff_tt / 1000.0
        md.append(f"| **Total** | — | **`{tot_cyc:,}`** | **`{tot_us:.2f}`** | **`{p_tot * tot_us:.1f}`** | |")
        md.append("")
    return "\n".join(md)


def cmd_metrics(run_dir, save_path, overlapped=False):
    vp = variant_paths(overlapped)
    final_dir = find_latest_final(run_dir, overlapped=overlapped)
    if not final_dir:
        sys.exit(f"ERROR: Could not find {os.path.relpath(vp['final'], REPO)}/metrics.json.")
    md = build_metrics_report(final_dir, overlapped=overlapped)
    save_result_file(f"metrics{vp['suffix']}.md", md)
    if save_path:
        out = os.path.join(REPO, save_path) if not os.path.isabs(save_path) else save_path
        os.makedirs(os.path.dirname(out), exist_ok=True)
        with open(out, "w") as f:
            f.write(md)
        print(f"{GREEN}{BOLD}Also saved:{RESET} {os.path.relpath(out, REPO)}")


def cmd_package(src_dir, overlapped=False):
    """Package a LibreLane run's final/ into final/ or final_overlapped/ per Dec 13 FAQ."""
    vp = variant_paths(overlapped)
    src = os.path.join(src_dir, "final") if os.path.isdir(os.path.join(src_dir, "final")) else src_dir
    if not os.path.isfile(os.path.join(src, "metrics.json")):
        sys.exit(f"ERROR: {src} does not contain metrics.json.")
    dst = vp["final"]
    if os.path.abspath(src) != os.path.abspath(dst):
        if os.path.exists(dst):
            shutil.rmtree(dst)
        shutil.copytree(src, dst, ignore=shutil.ignore_patterns(*EXCLUDED_FINAL_DIRS))
    else:
        for ex in EXCLUDED_FINAL_DIRS:
            p = os.path.join(dst, ex)
            if os.path.exists(p):
                shutil.rmtree(p)

    # Gzip gds/conv_accel.gds and any file > 100 MB with deterministic header (-n --best)
    gds_file = os.path.join(dst, "gds", "conv_accel.gds")
    targets = []
    if os.path.isfile(gds_file):
        targets.append(gds_file)
    for root, _, files in os.walk(dst):
        for fn in files:
            fp = os.path.join(root, fn)
            if fp.endswith(".gz"):
                continue
            if os.path.getsize(fp) > 100 * 1024 * 1024 and fp not in targets:
                targets.append(fp)

    for fp in targets:
        gz_fp = fp + ".gz"
        with open(fp, "rb") as fin, open(gz_fp, "wb") as fout:
            with gzip.GzipFile(filename="", mode="wb", fileobj=fout, compresslevel=9, mtime=0) as gz:
                shutil.copyfileobj(fin, gz)
        os.remove(fp)
        print(f"{DIM}Compressed: {os.path.relpath(gz_fp, REPO)}{RESET}")

    print(f"{GREEN}{BOLD}Packaged {vp['label']} final directory:{RESET} {os.path.relpath(dst, REPO)}/")


def cmd_check_sub():
    """Audit repository against docs/project.pdf and FAQ submission rules."""
    print(f"\n{BOLD}{CYAN}=== CMPG307 Submission & FAQ Compliance Audit ==={RESET}")
    issues = 0
    warns = 0

    def check(ok, msg, warn_only=False):
        nonlocal issues, warns
        if ok:
            print(f"  {GREEN}[PASS]{RESET} {msg}")
        elif warn_only:
            warns += 1
            print(f"  {YELLOW}[WARN]{RESET} {msg}")
        else:
            issues += 1
            print(f"  {RED}[FAIL]{RESET} {msg}")

    # 1. Icarus version
    _, _, iv_ver = find_iverilog()
    check("12.0" in iv_ver, f"Icarus Verilog 12.0 detected ({iv_ver})", warn_only=True)

    # 2. Required files
    for rel in [
        "rtl/conv_accel.v",
        "rtl/files.f",
        "config/config.json",
        "config/lib/sky130_sram_1kbyte_1rw1r_32x256_8_TT_1p8V_25C.lib",
        "config/lib/sky130_sram_2kbyte_1rw1r_32x512_8_TT_1p8V_25C.lib",
        "docs/design.md",
        "tb/tb_conv_accel.v",
        "tests/public/p1.in",
        "final/nl/conv_accel.nl.v",
        "final/metrics.json",
    ]:
        check(os.path.isfile(os.path.join(REPO, rel)), f"Required file exists: {rel}")

    # 3. File lists (rtl/files.f & rtl/files_overlapped.f)
    for fl_rel in ["rtl/files.f", "rtl/files_overlapped.f"]:
        fl_p = os.path.join(REPO, fl_rel)
        if not os.path.isfile(fl_p):
            check(False, f"File list present: {fl_rel}", warn_only=(fl_rel != "rtl/files.f"))
            continue
        with open(fl_p) as f:
            fl_lines = [l.strip() for l in f if l.strip() and not l.strip().startswith("//")]
        abs_l = [l for l in fl_lines if l.startswith("/")]
        pdk_l = [l for l in fl_lines if "sky130_sram_" in l]
        miss_l = [l for l in fl_lines if not l.startswith("+") and not os.path.isfile(os.path.join(REPO, l))]
        check(not abs_l and not pdk_l and not miss_l,
              f"{fl_rel}: valid relative paths, all files exist, no PDK models "
              f"(abs={len(abs_l)}, pdk={len(pdk_l)}, missing={len(miss_l)})")

    # 4. Patched OpenRAM .lib check (max_transition relaxed from 0.04 to 0.5)
    for lib_p in sorted(glob.glob(os.path.join(REPO, "config", "lib", "*.lib"))):
        with open(lib_p) as f:
            ltxt = f.read()
        has_004 = bool(re.search(r"max_transition\s*:\s*0\.04\b", ltxt))
        check(not has_004, f"{os.path.relpath(lib_p, REPO)}: max_transition patched (no 0.04 left)")

    # 5. Config checks (Base + Overlapped if present)
    for cfg_rel in ["config/config.json", "config/config_overlapped.json"]:
        cfg_p = os.path.join(REPO, cfg_rel)
        if not os.path.isfile(cfg_p):
            check(False, f"Overlapped config present: {cfg_rel}", warn_only=True)
            continue
        with open(cfg_p) as f:
            raw = f.read()
            cfg = json.loads(raw)
        bad_keys = [k for k in FORBIDDEN_CONFIG_KEYS if k in cfg]
        check(not bad_keys, f"{cfg_rel}: no forbidden SDC/timing keys (found: {bad_keys})")
        has_abs = bool(re.search(r'"/(home|Users|opt|usr)/', raw))
        check(not has_abs, f"{cfg_rel}: all paths are relative (no /home/ etc.)")

    # 4. final/ & final_overlapped/ cleanliness (Dec 13 FAQ)
    for fdir in ["final", "final_overlapped"]:
        fp = os.path.join(REPO, fdir)
        if not os.path.isdir(fp):
            check(False, f"{fdir}/ exists", warn_only=(fdir == "final_overlapped"))
            continue
        bad_dirs = [d for d in EXCLUDED_FINAL_DIRS if os.path.isdir(os.path.join(fp, d))]
        check(not bad_dirs, f"{fdir}/ excludes {sorted(EXCLUDED_FINAL_DIRS)} (found: {bad_dirs})")
        raw_gds = os.path.isfile(os.path.join(fp, "gds", "conv_accel.gds"))
        gz_gds = os.path.isfile(os.path.join(fp, "gds", "conv_accel.gds.gz"))
        check((not raw_gds) and gz_gds, f"{fdir}/gds/conv_accel.gds.gz compressed (no raw .gds)")
        # Stale-run guard: the RTL clock-gates through clk_gate.v (-> dlclkp ICG cells), so a
        # netlist without any dlclkp cell was synthesized from older RTL than the one submitted.
        nl_p = os.path.join(fp, "nl", "conv_accel.nl.v")
        if os.path.isfile(nl_p):
            with open(nl_p) as f:
                has_icg = "sky130_fd_sc_hd__dlclkp" in f.read()
            check(has_icg, f"{fdir}/nl matches current RTL (contains clk_gate ICG cells; else re-run the flow)")

    print("-" * 64)
    if issues == 0:
        print(f"{GREEN}{BOLD}Audit Result: PASS{RESET} ({warns} warnings)\n")
    else:
        print(f"{RED}{BOLD}Audit Result: {issues} FAIL(s), {warns} warning(s){RESET}\n")
        sys.exit(1)


def main():
    ap = argparse.ArgumentParser(description="Clean CLI for conv_accel RTL/GLS/unit tests, PPA metrics & packaging.")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_rtl = sub.add_parser("rtl", help="Run full-chip RTL + protocol monitor tests")
    p_rtl.add_argument("folders", nargs="*", help="Test folders or .in files (default: tests/public)")
    p_rtl.add_argument("--overlapped", action="store_true", help="Test overlapped bonus build (rtl/files_overlapped.f)")

    p_gls = sub.add_parser("gls", help="Run full-chip Gate-Level Simulation (GLS)")
    p_gls.add_argument("folders", nargs="*", help="Test folders or .in files (default: tests/public)")
    p_gls.add_argument("--overlapped", action="store_true", help="Test overlapped netlist (final_overlapped/)")

    sub.add_parser("unit", help="Run all 11 unit & subsystem testbenches")

    p_met = sub.add_parser("metrics", help="Print official CMPG307 PPA + signoff report")
    p_met.add_argument("run_dir", nargs="?", default=None, help="Optional run or final/ directory")
    p_met.add_argument("--overlapped", action="store_true", help="Read final_overlapped/metrics.json")
    p_met.add_argument("--save", default=None, help="Also save markdown report to another path")

    p_pkg = sub.add_parser("package", help="Package a LibreLane run's final/ per Dec 13 FAQ")
    p_pkg.add_argument("src_dir", help="Path to LibreLane run dir or final/ dir")
    p_pkg.add_argument("--overlapped", action="store_true", help="Package into final_overlapped/")

    sub.add_parser("check-sub", help="Audit repository against project.pdf & FAQ submission rules")

    p_all = sub.add_parser("all", help="Run unit + rtl + metrics in one command")
    p_all.add_argument("folders", nargs="*", help="Test folders for RTL (default: tests/public)")
    p_all.add_argument("--overlapped", action="store_true", help="Use overlapped build")

    args = ap.parse_args()
    if args.cmd == "rtl":
        run_full_sim("rtl", args.folders, overlapped=args.overlapped)
    elif args.cmd == "gls":
        run_full_sim("gls", args.folders, overlapped=args.overlapped)
    elif args.cmd == "unit":
        run_unit_tests()
    elif args.cmd == "metrics":
        cmd_metrics(args.run_dir, args.save, overlapped=args.overlapped)
    elif args.cmd == "package":
        cmd_package(args.src_dir, overlapped=args.overlapped)
    elif args.cmd == "check-sub":
        cmd_check_sub()
    elif args.cmd == "all":
        run_unit_tests()
        run_full_sim("rtl", args.folders, overlapped=args.overlapped)
        cmd_metrics(None, None, overlapped=args.overlapped)


if __name__ == "__main__":
    main()
