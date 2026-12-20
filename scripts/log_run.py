#!/usr/bin/env python3
"""
Append a LibreLane run's config knobs + PPA + signoff status to results/tuning_log.md
so the whole team can track experiments in git without repeating configs.

Usage:
  python3 scripts/log_run.py [run_dir] [who] [note]
  make log-run                                  # auto-picks newest run in config/runs/
  make log-run RUN=config/runs/<tag> NOTE="..."
"""

import datetime
import json
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RUNS_DIR = os.path.join(ROOT, "config", "runs")
LOG_PATH = os.path.join(ROOT, "results", "tuning_log.md")

P6_CYCLES_BASE = 20249  # 3,265 + 16,984 after the output_stage mux register (was 20,247)
P6_CYCLES_OVL = 19672   # first job accepted -> last done (batch overlap), current RTL

FORBIDDEN_KEYS = {
    "PNR_SDC_FILE", "SIGNOFF_SDC_FILE",
    "IO_DELAY_CONSTRAINT", "CLOCK_UNCERTAINTY_CONSTRAINT",
    "CLOCK_TRANSITION_CONSTRAINT", "TIME_DERATING_CONSTRAINT",
    "OUTPUT_CAP_LOAD", "SYNTH_DRIVING_CELL", "SYNTH_CLK_DRIVING_CELL",
}

HEADER = """# Team PnR Tuning Log (`conv_accel`)

Shared tracker for all LibreLane tuning runs. After each run, log & push with:

```bash
make log-run NOTE="short note"
git add results/tuning_log.md && git commit -m "tune: log run" && git push
```

| Status | Run Tag | Logged | Who | Mode | Config Knobs | `T_eff` (ns) | `ws_ss` (ns) | PPA Area (mm²) | Power (mW) | `p6` Time (ms) | `p6` Energy (µJ) | Signoff (`M-DRC`/`K-DRC`/`LVS`/`Ant`/`XOR`/`S_tt`/`H_tt`) | HoldBufs | Note |
| :---: | :--- | :---: | :--- | :---: | :--- | ---: | ---: | ---: | ---: | ---: | ---: | :---: | ---: | :--- |
"""


def git_user():
    try:
        out = subprocess.check_output(
            ["git", "config", "user.name"], cwd=ROOT, text=True
        ).strip()
        if out:
            return out.split()[0]
    except Exception:
        pass
    return os.environ.get("USER", "team")


def load_json(path):
    if os.path.isfile(path):
        with open(path) as f:
            return json.load(f)
    return {}


def newest_run_dir():
    if not os.path.isdir(RUNS_DIR):
        return None
    dirs = [
        os.path.join(RUNS_DIR, d)
        for d in os.listdir(RUNS_DIR)
        if os.path.isdir(os.path.join(RUNS_DIR, d))
    ]
    if not dirs:
        return None
    return max(dirs, key=os.path.getmtime)


def last_step_name(run_dir):
    steps = sorted(
        d for d in os.listdir(run_dir)
        if os.path.isdir(os.path.join(run_dir, d)) and d[:2].isdigit()
    )
    return steps[-1] if steps else "unknown"


def fmt_knobs(cfg):
    clk = cfg.get("CLOCK_PERIOD", 24)
    synth = cfg.get("SYNTH_STRATEGY", "AREA 0")
    h_pl = cfg.get("PL_RESIZER_HOLD_SLACK_MARGIN", 0.1)
    h_grt = cfg.get("GRT_RESIZER_HOLD_SLACK_MARGIN", 0.05)
    post_grt = "T" if cfg.get("RUN_POST_GRT_RESIZER_TIMING", False) else "F"
    parts = [f"CLK={clk}", str(synth), f"H={h_pl}/{h_grt}", f"PGRT={post_grt}"]
    if cfg.get("CTS_BALANCE_LEVELS"):
        parts.append("CTS_BAL=T")
    if cfg.get("PL_RESIZER_ALLOW_SETUP_VIOS") or cfg.get("GRT_RESIZER_ALLOW_SETUP_VIOS"):
        parts.append("ASV=T")
    for k, tag in (("RSZ_CORNERS", "RSZC"), ("MAX_FANOUT_CONSTRAINT", "FO"), ("FP_CORE_UTIL", "UTIL")):
        if cfg.get(k) is not None:
            parts.append(f"{tag}={cfg[k]}")
    if "no_synth" in str(cfg.get("SYNTH_EXCLUDED_CELL_FILE", "")) and "openlane" not in str(cfg.get("SYNTH_EXCLUDED_CELL_FILE", "")):
        parts.append("X1=T")   # custom synth exclusion list: _1 logic cells allowed
    if cfg.get("CTS_ROOT_BUFFER") and "clkbuf_16" not in cfg["CTS_ROOT_BUFFER"]:
        parts.append("CTSROOT=" + cfg["CTS_ROOT_BUFFER"].split("__")[-1])
    if cfg.get("EXTRA_EXCLUDED_CELLS"):
        parts.append("EXCL=" + "+".join(c.split("__")[-1].rstrip("*") for c in cfg["EXTRA_EXCLUDED_CELLS"]))
    if cfg.get("GRT_ANTENNA_REPAIR_MARGIN") not in (None, 10):
        parts.append(f"ANTM={cfg['GRT_ANTENNA_REPAIR_MARGIN']}")
    for k, tag in (("DESIGN_REPAIR_MAX_SLEW_PCT", "SLEW%"), ("DESIGN_REPAIR_MAX_CAP_PCT", "CAP%")):
        if cfg.get(k) is not None:
            parts.append(f"{tag}={cfg[k]}")
    if cfg.get("PL_TARGET_DENSITY_PCT") is not None:
        parts.append(f"DENS={cfg['PL_TARGET_DENSITY_PCT']}")
    die = cfg.get("DIE_AREA")
    if die and die != [0, 0, 1600, 1500]:
        parts.append(f"DIE={die[2]}x{die[3]}")
    return ", ".join(parts)


def main():
    arg_run = sys.argv[1] if len(sys.argv) >= 2 and sys.argv[1] else ""
    who = sys.argv[2] if len(sys.argv) >= 3 and sys.argv[2] else git_user()
    note = sys.argv[3] if len(sys.argv) >= 4 else ""

    if arg_run:
        run_dir = arg_run.rstrip("/")
        if not os.path.isabs(run_dir):
            run_dir = os.path.join(ROOT, run_dir)
    else:
        run_dir = newest_run_dir()
        if not run_dir:
            print("ERROR: No runs found in config/runs/. Pass a run_dir explicitly.")
            sys.exit(1)

    if not os.path.isdir(run_dir):
        print(f"ERROR: Directory not found: {run_dir}")
        sys.exit(1)

    run_tag = os.path.basename(run_dir)
    run_time = datetime.datetime.fromtimestamp(os.path.getmtime(run_dir)).strftime("%m-%d %H:%M")

    # Load resolved config (contains full LibreLane 3.0.14 resolved parameters)
    cfg = {}
    for cand in ("resolved.json", "config.json"):
        p = os.path.join(run_dir, cand)
        if os.path.isfile(p):
            cfg = load_json(p)
            break
    if not cfg:
        cfg = load_json(os.path.join(ROOT, "config", "config.json"))

    # Check raw config.json (if saved) for forbidden keys
    raw_cfg = load_json(os.path.join(run_dir, "config.json"))
    bad_keys = sorted(k for k in FORBIDDEN_KEYS if k in raw_cfg)

    defines = cfg.get("VERILOG_DEFINES") or []
    is_ovl = "OVERLAPPED" in defines or "ovl" in run_tag.lower()
    mode = "OVL" if is_ovl else "BASE"
    p6_cycles = P6_CYCLES_OVL if is_ovl else P6_CYCLES_BASE
    if os.environ.get("P6_CYCLES"):  # override for RTL variants (e.g. ring-buffer base: 21206)
        p6_cycles = int(os.environ["P6_CYCLES"])
    knobs = fmt_knobs(cfg)

    metrics_path = os.path.join(run_dir, "final", "metrics.json")
    if not os.path.isfile(metrics_path):
        metrics_path = os.path.join(run_dir, "metrics.json")

    if not os.path.isfile(metrics_path):
        # Mid-flow crash / abort — still log it so teammates don't repeat a broken config!
        failed_at = last_step_name(run_dir)
        status = "ABORTED ❌"
        fail_note = f"stopped at {failed_at}" + (f"; {note}" if note else "")
        row = (
            f"| {status} | `{run_tag}` | `{run_time}` | {who} | {mode} | `{knobs}` "
            f"| `—` | `—` | `—` | `—` | `—` | `—` | `aborted` | `—` | {fail_note} |"
        )
    else:
        m = load_json(metrics_path)
        clk = float(cfg.get("CLOCK_PERIOD", 24))
        ws_tt = float(m.get("timing__setup__ws__corner:nom_tt_025C_1v80", 0.0))
        ws_ss = float(m.get("timing__setup__ws__corner:max_ss_100C_1v60",
                            m.get("timing__setup__ws__corner:nom_ss_100C_1v60", 0.0)))
        t_eff = clk - ws_tt

        std_area = float(m.get("design__instance__area__stdcell", 0.0))
        mac_area = float(m.get("design__instance__area__macros", 0.0))
        ppa_area_mm2 = (std_area + mac_area) / 1e6

        power_mw = float(m.get("power__total", 0.0)) * 1e3
        time_ms = (p6_cycles * t_eff) / 1e6
        energy_uj = power_mw * time_ms

        mdrc = int(m.get("magic__drc_error__count", -1))
        kdrc = int(m.get("klayout__drc_error__count", -1))
        lvs = int(m.get("design__lvs_error__count", -1))
        ant = int(m.get("antenna__violating__nets", 0)) + int(m.get("antenna__violating__pins", 0))
        xor = int(m.get("design__xor_difference__count", -1))
        # Setup is judged at the typical corners only (project.pdf: "Timing is judged at the typical
        # corner only"; LibreLane's own setup checker uses TIMING_VIOLATION_CORNERS = *tt*).
        # Hold is judged at the typical corner only too (TA, Dec 20: "Violations at the ss and ff
        # corners do not count"; hold must be timing__hold_vio__count__corner:nom_tt_025C_1v80 == 0).
        # A clean flow is DRC (Magic + KLayout), LVS, antenna and XOR. LibreLane still checks hold at
        # every corner and ends with an error after final/ is written: such a run counts.
        tt_keys = [k for k in m if k.startswith("timing__setup_vio__count__corner:") and "_tt_" in k]
        svio = sum(int(m[k]) for k in tt_keys) if tt_keys else int(m.get("timing__setup_vio__count", -1))
        svio_tt = sum(
            int(m.get(f"timing__setup_vio__count__corner:{c}", 0))
            for c in ("nom_tt_025C_1v80", "min_tt_025C_1v80", "max_tt_025C_1v80")
        )
        hvio_all = int(m.get("timing__hold_vio__count", -1))  # all 9 corners (not graded)
        hvio = int(m.get("timing__hold_vio__count__corner:nom_tt_025C_1v80", hvio_all))
        hold_bufs = int(m.get("design__instance__count__class:timing_repair_buffer", 0))

        clean = (mdrc == 0 and kdrc == 0 and lvs == 0 and ant == 0 and xor == 0 and svio_tt == 0 and hvio == 0)
        if bad_keys:
            status = "ILLEGAL ⛔"
            note = f"FORBIDDEN KEYS: {','.join(bad_keys)}" + (f"; {note}" if note else "")
        else:
            status = "CLEAN ✅" if clean else "FAIL ❌"
            if clean and hvio_all > 0:
                note = f"{hvio_all} ss/ff hold vio (not graded)" + (f"; {note}" if note else "")

        signoff = f"{mdrc}/{kdrc}/{lvs}/{ant}/{xor}/{svio_tt}/{hvio}"
        row = (
            f"| {status} | `{run_tag}` | `{run_time}` | {who} | {mode} | `{knobs}` "
            f"| `{t_eff:.3f}` | `{ws_ss:+.2f}` | `{ppa_area_mm2:.4f}` | `{power_mw:.2f}` "
            f"| **`{time_ms:.4f}`** | **`{energy_uj:.3f}`** | `{signoff}` | `{hold_bufs}` | {note} |"
        )

    os.makedirs(os.path.dirname(LOG_PATH), exist_ok=True)
    if not os.path.isfile(LOG_PATH):
        with open(LOG_PATH, "w") as f:
            f.write(HEADER)

    with open(LOG_PATH) as f:
        existing = f.read()

    if f"| `{run_tag}` |" in existing:
        lines = existing.splitlines()
        lines = [row if f"| `{run_tag}` |" in ln else ln for ln in lines]
        with open(LOG_PATH, "w") as f:
            f.write("\n".join(lines) + "\n")
        action = "Updated"
    else:
        with open(LOG_PATH, "a") as f:
            f.write(row + "\n")
        action = "Appended"

    print(f"\n{action} row in results/tuning_log.md:\n")
    print(row)
    print("\nShare with your team:")
    print(f'  git add results/tuning_log.md && git commit -m "tune: log {run_tag} ({who})" && git push\n')


if __name__ == "__main__":
    main()
