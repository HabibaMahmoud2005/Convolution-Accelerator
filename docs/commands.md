# All Commands in One Place


- Run every command from the **repository root**.
- Run `make` (or `make help`) at any time to list the shortcuts.
- Simulation and metrics commands print a summary table and save a Markdown report into `results/`.
- LibreLane commands run **inside** the Nix shell. Everything else runs in regular WSL.

---

## 0. Repository Map

| Path | Content |
|---|---|
| `rtl/conv_accel.v` | Top module with the exact ports |
| `rtl/files.f` | Base design file list (compile order). Used by iverilog only |
| `rtl/files_overlapped.f` | Overlapped (bonus) file list, adds `+define+OVERLAPPED` |
| `config/config.json` | LibreLane config, base design |
| `config/config_overlapped.json` | LibreLane config, overlapped design |
| `tb/tb_conv_accel.v` | Full-design testbench (runs the jobs of one test back to back) |
| `model/gold.py` | Gold model and test generator |
| `tests/public/`, `tests/mine/` | Tests: `<name>.in` (jobs and stalls) and `<name>.exp` (expected outputs) |
| `scripts/check.py` | Compares `.out` with `.exp` |
| `scripts/test_and_report.py` | Engine behind the `make` shortcuts |
| `scripts/log_run.py` | Appends a run to `results/tuning_log.md` |
| `results/` | Saved reports and the team tuning log |
| `final/`, `final_overlapped/` | Packaged submission folders |

> LibreLane reads only `VERILOG_FILES` in the config. It does **not** read `files.f`.
> Keep the two lists in sync by hand.

---

## 1. Environment Paths

```bash
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"       # SRAM macro models
CELLS="$PDK/libs.ref/sky130_fd_sc_hd/verilog"                # standard-cell models
```

`$MACROS` must be defined in the terminal you use. If it is empty, iverilog fails with
`Unknown module type: sky130_sram_...`. The `make` shortcuts set it for you.

Icarus Verilog 12.0 (`/usr/bin/iverilog`) is preferred, per FAQ Dec 14.

---

## 2. Quick Reference: `make` Shortcuts

### 2.1 Simulation and verification

| Command | What it runs | Saved report |
|---|---|---|
| `make unit` | All 11 unit and subsystem testbenches | `results/unit_tests.md` |
| `make rtl` | Base RTL + monitor on `tests/public` | `results/rtl_tests.md` |
| `make rtl-all` | Base RTL + monitor on `tests/public` + `tests/mine` | `results/rtl_tests.md` |
| `make rtl-one T=tests/public/p6` | Base RTL on a single test | `results/rtl_tests.md` |
| `make rtl-ovl` | Overlapped RTL + monitor on `tests/public` | `results/rtl_overlapped_tests.md` |
| `make rtl-ovl-all` | Overlapped RTL + monitor on `tests/public` + `tests/mine` | `results/rtl_overlapped_tests.md` |
| `make gls` | Base zero-delay GLS (`final/nl/conv_accel.nl.v`) on `tests/public` | `results/gls_tests.md` |
| `make gls-all` | Base GLS on `tests/public` + `tests/mine` | `results/gls_tests.md` |
| `make gls-ovl` | Overlapped GLS (`final_overlapped/nl/conv_accel.nl.v`) on `tests/public` | `results/gls_overlapped_tests.md` |
| `make gls-ovl-all` | Overlapped GLS on `tests/public` + `tests/mine` | `results/gls_overlapped_tests.md` |

### 2.2 PPA metrics, packaging and audit

| Command | What it does |
|---|---|
| `make metrics` | Official PPA scorecard for the base design, saved to `results/metrics.md` |
| `make metrics-ovl` | Same for the overlapped design, saved to `results/metrics_overlapped.md` |
| `make package RUN=<dir>` | Copies the run's `final/` into `final/`, strips `odb/`, `mag/`, `mag_gds/`, `klayout_gds/`, and gzips `gds/conv_accel.gds` |
| `make package-ovl RUN=<dir>` | Same, into `final_overlapped/` |
| `make check-sub` | Audits the repo against `docs/project.pdf` and the FAQ (required files, relative paths, forbidden SDC keys, `final/` cleanliness, Icarus 12.0) |

### 2.3 Flow and utilities

| Command | What it does |
|---|---|
| `make flow` | `librelane config/config.json` (inside the LibreLane shell) |
| `make flow-ovl` | `librelane config/config_overlapped.json` (inside the LibreLane shell) |
| `make log-run RUN=<dir> WHO=<name> NOTE="<text>"` | Appends the run to `results/tuning_log.md` |
| `make gen-tests` | Regenerates the custom stress tests in `tests/mine/` |
| `make docs` | Regenerates all `.tex` files and `docs/journey/index.html` from Markdown |
| `make clean` | Removes `*.vvp`, `*.vcd`, `tests/public/*.out`, `tests/mine/*.out` |

Direct Python CLI (same engine, handy for one test or a custom save path):

```bash
python3 scripts/test_and_report.py rtl tests/public/p6
python3 scripts/test_and_report.py rtl --overlapped tests/public/p6
python3 scripts/test_and_report.py metrics --save docs/latest_metrics.md
```

---

## 3. RTL Simulation (manual iverilog)

```bash
iverilog -g2005 -s tb_conv_accel -o sim.vvp -c rtl/files.f tb/tb_conv_accel.v $MACROS
vvp -n sim.vvp +test=tests/public/p1 | grep -Ev " (Reading|Writing) "          # one test
for t in tests/public/*.in; do vvp -n sim.vvp +test=${t%.in}; done | grep -Ev " (Reading|Writing) "
python3 scripts/check.py tests/public
```

Overlapped design: use `rtl/files_overlapped.f` instead of `rtl/files.f`.

With the protocol monitor (as `make rtl` does):

```bash
iverilog -g2005 -s tb_conv_accel -s tb_top_monitor -o sim.vvp -c rtl/files.f \
  tb/tb_conv_accel.v tb/tb_top_monitor.v $MACROS
vvp -n sim.vvp +test=tests/public/p1        # monitor errors print "[MON] ERROR"
```

`tb_top_monitor` must be compiled together with `tb_conv_accel`. Compiled alone it cannot bind the
`tb_conv_accel.dut...` hierarchy and fails.

Plusargs:

| Plusarg | Effect |
|---|---|
| `+test=<path>` | Reads `<path>.in`, writes `<path>.out` (no extension in the path) |
| `+out=<file>` | Writes the recorded outputs to another file |
| `+vcd` | Also writes `tb_conv_accel.vcd` (waveforms, for GTKWave) |

The SRAM macro models print a line per read and write, so pipe through `grep -Ev " (Reading|Writing) "`.

### Unit testbenches (one at a time)

```bash
iverilog -g2005 -s tb_pe -o sim_pe.vvp -c rtl/files.f tb/tb_pe.v $MACROS
vvp -n sim_pe.vvp
```

Testbenches: `tb_pe`, `tb_scaler`, `tb_systolic_array`, `tb_feeders`, `tb_image_reader`,
`tb_input_loader`, `tb_input_srams`, `tb_input_to_array`, `tb_output_sram`, `tb_output_stage`,
`tb_output_streamer`. Each prints `ALL TESTS PASSED` (or `PASS`) when it succeeds.
`make unit` runs all of them.

---

## 4. Checking Results

```bash
python3 scripts/check.py tests/public                      # every test in a folder
python3 scripts/check.py tests/public/p1 tests/mine/t1     # chosen tests
```


---

## 5. Making New Tests

```bash
python3 model/gold.py make tests/mine/t1 --job N=20,K=5,M=77,s=9 --job N=16,K=2,M=1,s=0
python3 model/gold.py make tests/mine/t2 --job N=24,K=7,M=200,s=14,data=ramp \
  --stall-in 30,4 --stall-out 50,8 --seed 5
python3 model/gold.py --help
```

- Each `--job` adds one job. Jobs run back to back in the given order.
- Job fields: `N`, `K`, `M`, `s`. `data` is `random` (0 to 255), `small` (0 to 7), `ones`, `max` or `ramp`. `seed` seeds the data.
- `--stall-in P,L`: before each input word, with probability P %, `in_valid` is 0 for 1 to L cycles.
- `--stall-out P,L`: on each cycle, with probability P %, `out_ready` is 0 for 1 to L cycles.
- `--start-delay D`: `start` of each job is raised 0 to D cycles late.
- Any kernel and image can be written from Python with `gold.write_test()` (see `model/gold.py`).
- `make gen-tests` regenerates the team's stress tests in `tests/mine/`.

---

## 6. Physical Flow (LibreLane)

LibreLane 3.0.14 runs inside its Nix shell. Each run is written to `config/runs/<tag>/`.

```bash
nix-shell ~/librelane/shell.nix      # enter the environment (once per terminal)

librelane config/config.json --run-tag final_base                # base design
librelane config/config_overlapped.json --run-tag final_ovl      # overlapped (bonus) design
librelane config/config.json --run-tag final_base --overwrite    # re-use an existing tag
```

Run several experiments without editing the main config, using a small override file
(the last file wins):

```bash
cat > config/exp.json <<'EOF'
{ "CLOCK_PERIOD": 13, "RUN_POST_GRT_RESIZER_TIMING": false }
EOF
librelane config/config.json config/exp.json --run-tag clk13
grep -E "\"CLOCK_PERIOD\"|RUN_POST_GRT_RESIZER_TIMING|HOLD_SLACK_MARGIN" config/runs/clk13/resolved.json
```

Run in the background so the run survives closing the terminal:

```bash
setsid nohup nix-shell ~/librelane/shell.nix --run \
  "librelane config/config.json --run-tag clk13" > config/runs/clk13.log 2>&1 &
tail -f config/runs/clk13.log
```

Rules of thumb:

- One flow at a time (6 to 7 GB RAM each). Do not edit `rtl/` or the config while a run is going.
- A run takes about 2.5 hours.
- Use a new `--run-tag` for every run, or `--overwrite` to reuse one.

Re-run only some steps of an existing run (for example Magic DRC after a config change).
`<NN>` is the number of the step folder whose output is the starting point:

```bash
librelane config/config.json --run-tag drccheck \
  --with-initial-state config/runs/final_base/<NN>-checker-xor/state_out.json \
  --from Magic.DRC --to Checker.MagicDRC
```

### Is the run finished?

```bash
pgrep -a openroad                       # prints something while a flow is running
ls -d config/runs/<tag>/[0-9]*/ | tail -2      # last step reached
ls config/runs/<tag>/final/metrics.json        # exists when the flow reached the end
less config/runs/<tag>/error.log               # flow errors, if any
```

`error.log` lines about unknown SRAM layers are harmless.

### Read the results

Every count must be 0. The setup slack at the typical corner gives the effective clock period
(`T_eff = CLOCK_PERIOD - tt setup slack`).

```bash
python3 -c "import json; m=json.load(open('config/runs/<tag>/final/metrics.json')); \
[print(k, m.get(k)) for k in ['magic__drc_error__count','klayout__drc_error__count', \
'design__lvs_error__count','route__drc_errors','antenna__violating__nets','antenna__violating__pins', \
'design__xor_difference__count','timing__setup_vio__count__corner:nom_tt_025C_1v80', \
'timing__hold_vio__count__corner:nom_tt_025C_1v80','timing__setup__ws__corner:nom_tt_025C_1v80', \
'power__total','design__instance__area__stdcell','design__instance__area__macros']]"
```


---

## 7. Packaging, GLS and Submission Audit

```bash
make package RUN=config/runs/final_base         # copies runs/<tag>/final -> final/ (gzips the GDS)
make package-ovl RUN=config/runs/final_ovl      # same, into final_overlapped/
make gls-all                                    # GLS of final/nl on tests/public and tests/mine
make metrics                                    # PPA report from final/metrics.json
make check-sub                                  # submission layout and rules audit
```

- `package` and `package-ovl` overwrite the existing folder. Back it up first if you still need it:
  `cp -r final_overlapped /tmp/final_overlapped_old`.
- `metrics` and `metrics-ovl` read the packaged folder, so run them **after** packaging.
- Manual gate-level simulation of the submitted netlist:

```bash
iverilog -g2012 -DFUNCTIONAL -DUNIT_DELAY=#1 -s tb_conv_accel -o gls.vvp \
  tb/tb_conv_accel.v final/nl/conv_accel.nl.v \
  $CELLS/primitives.v $CELLS/sky130_fd_sc_hd.v $MACROS
for t in tests/public/*.in; do vvp -n gls.vvp +test=${t%.in}; done | grep -Ev " (Reading|Writing) "
python3 scripts/check.py tests/public
```

---

## 8. Tuning Log

```bash
python3 scripts/log_run.py config/runs/<tag> "<Your name>" "<short note>"
tail -3 results/tuning_log.md
# or
make log-run RUN=config/runs/<tag> WHO="<Your name>" NOTE="<short note>"
```

---
