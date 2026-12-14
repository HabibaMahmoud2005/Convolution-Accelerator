# Quick Commands

Every command prints a clean summary to the terminal and automatically saves (overwriting the previous run) to its own file inside `results/`:

| Command | What it runs | Saved result file (overwritten each run) |
| :--- | :--- | :--- |
| `python3 scripts/test_and_report.py rtl` | Full-chip RTL + protocol monitor on `tests/public` | `results/rtl_tests.md` |
| `python3 scripts/test_and_report.py rtl tests/public tests/mine` | Full-chip RTL on public + custom stress tests | `results/rtl_tests.md` |
| `python3 scripts/test_and_report.py gls` | Gate-Level Simulation on `final/nl/conv_accel.nl.v` | `results/gls_tests.md` |
| `python3 scripts/test_and_report.py unit` | All 10 unit & subsystem testbenches | `results/unit_tests.md` |
| `python3 scripts/test_and_report.py metrics` | LibreLane PPA, clock/$F_{\max}$, power, DRC & LVS report | `results/metrics.md` |
| `python3 scripts/test_and_report.py all` | Run `unit` + `rtl` + `metrics` in one shot | `results/{unit_tests,rtl_tests,metrics}.md` |

## Extra Flow Commands

```bash
# Generate extra edge/stress tests into tests/mine/
bash scripts/gen_tests.sh

# Run LibreLane full RTL-to-GDS flow (inside nix-shell / LibreLane env)
librelane config/config.json
```
