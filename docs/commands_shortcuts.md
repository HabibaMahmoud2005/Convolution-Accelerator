# Quick Commands & Shortcuts

All complex tool paths (`iverilog 12.0`, PDK SRAM macros, `check.py`, `final/` packaging) are wrapped in the root `Makefile` and `scripts/test_and_report.py`.  
Run `make` (or `make help`) from the repository root at any time to see the list.

Every test and metrics command prints a clean summary table to the terminal and automatically saves its Markdown report into `results/`.

---

## 1. Simulation & Verification

| Shortcut | What it runs | Saved report |
| :--- | :--- | :--- |
| `make unit` | All **11** unit & subsystem testbenches | `results/unit_tests.md` |
| `make rtl` | **Base** full-chip RTL + monitor on `tests/public` | `results/rtl_tests.md` |
| `make rtl-all` | **Base** full-chip RTL + monitor on `tests/public` + `tests/mine` | `results/rtl_tests.md` |
| `make rtl-one T=...` | **Base** full-chip RTL on a single test (e.g., `T=tests/public/p6`) | `results/rtl_tests.md` |
| `make rtl-ovl` | **Overlapped** full-chip RTL + monitor on `tests/public` | `results/rtl_overlapped_tests.md` |
| `make rtl-ovl-all` | **Overlapped** full-chip RTL + monitor on `tests/public` + `tests/mine` | `results/rtl_overlapped_tests.md` |
| `make gls` | **Base** zero-delay GLS (`final/nl/conv_accel.nl.v`) on `tests/public` | `results/gls_tests.md` |
| `make gls-all` | **Base** zero-delay GLS on `tests/public` + `tests/mine` | `results/gls_tests.md` |
| `make gls-ovl` | **Overlapped** zero-delay GLS (`final_overlapped/nl/conv_accel.nl.v`) on `tests/public` | `results/gls_overlapped_tests.md` |
| `make gls-ovl-all` | **Overlapped** zero-delay GLS on `tests/public` + `tests/mine` | `results/gls_overlapped_tests.md` |

> **Note**: All simulations automatically prefer `/usr/bin/iverilog` (Icarus Verilog **12.0**, per FAQ Dec 14).

---

## 2. PPA Metrics, Packaging & Submission Audit

| Shortcut | What it does |
| :--- | :--- |
| `make metrics` | Prints the official **CMPG307 PPA Scorecard** (Effective Clock, PPA Area, `p6` Time & Energy, Signoff Checks) for **Base** → saves `results/metrics.md` |
| `make metrics-ovl` | Same PPA Scorecard for **Overlapped** → saves `results/metrics_overlapped.md` |
| `make package RUN=<dir>` | Copies a LibreLane run's `final/` into `final/`, **strips** `odb/`, `mag/`, `mag_gds/`, `klayout_gds/`, and **gzips** `gds/conv_accel.gds` (Dec 13 FAQ) |
| `make package-ovl RUN=<dir>` | Same packaging into `final_overlapped/` |
| `make check-sub` | Audits the entire repo against `docs/project.pdf` & FAQ rules (required files, relative paths, forbidden SDC keys, `final/` cleanliness, Icarus 12.0) |

---

## 3. Flow & Utility Commands

| Shortcut | What it does |
| :--- | :--- |
| `make flow` | Runs LibreLane on `config/config.json` (run inside LibreLane shell) |
| `make flow-ovl` | Runs LibreLane on `config/config_overlapped.json` (run inside LibreLane shell) |
| `make gen-tests` | Regenerates all custom edge/stress tests in `tests/mine/` |
| `make docs` | Regenerates all `.tex` files and syncs `docs/journey/index.html` from Markdown |
| `make clean` | Removes temporary `.vvp`, `.vcd`, and `.out` files |

---

## 4. Direct Python CLI (Optional)

If you want to run a single test file (e.g., `p6` only) or save metrics to a custom path:
```bash
python3 scripts/test_and_report.py rtl tests/public/p6
python3 scripts/test_and_report.py rtl --overlapped tests/public/p6
python3 scripts/test_and_report.py metrics --save docs/latest_metrics.md
```
