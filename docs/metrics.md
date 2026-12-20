# `conv_accel` — Final PPA, Verification & Tuning Report

| | |
| :--- | :--- |
| **Design** | Convolution accelerator (`conv_accel`) |
| **Process / Flow** | `sky130A` / LibreLane 3.0.14 |
| **Reporting corner** | Typical, `nom_tt_025C_1v80` |
| **Variants** | BASE (primary) and OVERLAPPED (bonus) |
| **Report date** | 2026-12-20 |

## Contents
1. Executive summary
2. Final design — BASE
3. Final design — BONUS (OVERLAPPED)
4. Functional verification (unit, RTL, gate-level)
5. Tuning summary
6. Notes & definitions

---

## 1. Executive Summary

| Metric | BASE (final) | BONUS — OVERLAPPED (final) |
| :--- | ---: | ---: |
| Source run (tracker tag) | `final` (`ppa_v3_ring_champ`) | `final_overlapped` (`ppa_v3_ovl_safe_final`) |
| Clock target | `9.50 ns` | `11.00 ns` |
| **Effective clock period** | **`8.716 ns`** (`114.73 MHz`) | **`9.630 ns`** (`103.84 MHz`) |
| **PPA area** | **`1.1778 mm²`** | **`1.4657 mm²`** |
| Std-cell / macro area | `0.5119` / `0.6660 mm²` | `0.5152` / `0.9505 mm²` |
| OpenRAM macros | `3` | `4` |
| **Total power** | **`11.27 mW`** | **`77.87 mW`** |
| `p6` cycles | `21,206` | `21,108` |
| **`p6` time** | **`0.1848 ms`** | **`0.2033 ms`** |
| **`p6` energy** | **`2.082 µJ`** | **`15.830 µJ`** |
| Public benchmark total (p1–p6) | `28,579` cyc / `249.09 µs` / `2.806 µJ` | `28,741` cyc / `276.79 µs` / `21.555 µJ` |
| Signoff (Route DRC / KLayout / Magic / LVS / Antenna / XOR) | `0 / 0 / 0 / 0 / 0 / 0` — all PASS | `0 / 0 / 0 / 0 / 0 / 0` — all PASS |
| Unit & subsystem testbenches | `11/11` PASS | `11/11` PASS (design-independent run) |
| RTL full-chip regression | `147/147` PASS | `147/147` PASS |
| Gate-level (GLS) regression | `147/147` PASS | `147/147` PASS |
| Regression cycles (147 jobs) | `550,592` | `614,458` |

**Key points**
- Both final designs are fully clean: zero DRC, LVS, antenna and XOR violations, and RTL and gate-level regressions pass 147/147 with no protocol-monitor errors.
- The BASE design is the stronger PPA point: `8.716 ns` clock, `1.1778 mm²` and `11.27 mW` give `2.082 µJ` on `p6`.
- The OVERLAPPED variant needs slightly fewer `p6` cycles (`21,108` vs `21,206`, −0.5%). It runs a slower clock (`9.630 ns`), uses 4 macros and draws about 6.9× the power, so BASE leads on time, area and energy.

---

## 2. Final Design — BASE

**Source run**: `final` (tracker tag `ppa_v3_ring_champ`) — PDK: `sky130A`, Flow: LibreLane 3.0.14

### 2.1 PPA Scorecard (Typical Corner `nom_tt_025C_1v80`)

| Metric | Value | Formula / Notes |
| :--- | ---: | :--- |
| **Effective Clock Period** | **`8.716 ns`** (`114.73 MHz`) | `CLOCK_PERIOD (9.50) - ws_tt (+0.784)` |
| **PPA Area** | **`1.1778 mm²`** | `stdcell (0.5119) + macros (0.6660)` *(die area excluded)* |
| **Total Power** | **`11.27 mW`** | `power__total = 0.011266 W` |
| **Reference Workload (`p6`) Cycles** | **`21,206`** | `N=64, K=3` + `N=64, K=16` |
| **Reference Workload (`p6`) Time** | **`0.1848 ms`** | `cycles × effective_clock_period` |
| **Reference Workload (`p6`) Energy** | **`2.082 µJ`** | `power × time` |

### 2.2 Area, Resources & Timing Details

| Metric | Value | Notes |
| :--- | ---: | :--- |
| **Die Area** | `2.400 mm²` (`2,400,000 µm²`) | |
| **Core Area** | `2.347 mm²` (`2,346,650 µm²`) | |
| **Standard-Cell Area** | `0.5119 mm²` (`511,876 µm²`) | `30.5%` stdcell util (`83,001` cells) |
| **SRAM Macro Area** | `0.6660 mm²` (`665,964 µm²`) | `3` OpenRAM macros (6 KB ≤ 8 KB) |
| **Sequential Cells (FFs)** | `5,458` | Post-PnR register count |
| **Total Wirelength** | `1.575 m` (`1,574,921 µm`) | |
| **Worst-Corner Setup Slack** | `-8.289 ns` | T_min = `17.79 ns` (F_max = `56.22 MHz`) |
| **Worst-Corner Hold Slack** | `+0.136 ns` | Setup/Hold vio: `8576 / 0` |
| **Max Slew / Max Cap Warnings** | `19044` / `154` | |
| **Worst IR Drop (`VPWR`)** | `0.953 mV` | Min rail = `1.7991 V` |

### 2.3 Physical Verification (Signoff)

| Check | Result | Count |
| :--- | :---: | ---: |
| **Detailed Route DRC** | PASS | `0` |
| **KLayout DRC** | PASS | `0` |
| **Magic DRC** | PASS | `0` |
| **Netgen LVS** | PASS | `0` |
| **Antenna Check** | PASS | `0` nets / `0` pins |
| **GDS XOR** | PASS | `0` |

### 2.4 Public Benchmark Breakdown (Effective Clock `8.716 ns`, Power `11.27 mW`)

| Test | Job (`N, K, M, s`) | Cycles | Time (µs) | Energy (nJ) | Status |
| :--- | :--- | ---: | ---: | ---: | :---: |
| `p1` | Job 0 (`N=16, K=3, M=1, s=0`) | `271` | `2.36` | `26.6` | **PASS** |
| `p2` | Job 0 (`N=20, K=4, M=139, s=18`) | `495` | `4.31` | `48.6` | **PASS** |
| `p3` | Job 0 (`N=32, K=13, M=193, s=22`) | `2,336` | `20.36` | `229.4` | **PASS** |
| `p4` | Job 0 (`N=16, K=2, M=176, s=16`) | `231` | `2.01` | `22.7` | **PASS** |
| `p4` | Job 1 (`N=40, K=7, M=155, s=20`) | `2,790` | `24.32` | `274.0` | **PASS** |
| `p4` | Job 2 (`N=16, K=3, M=1, s=0`) | `271` | `2.36` | `26.6` | **PASS** |
| `p5` | Job 0 (`N=24, K=5, M=172, s=19`) | `979` | `8.53` | `96.1` | **PASS** |
| `p6` | Job 0 (`N=64, K=3, M=129, s=17`) | `3,757` | `32.75` | `368.9` | **PASS** |
| `p6` | Job 1 (`N=64, K=16, M=138, s=22`) | `17,449` | `152.08` | `1713.4` | **PASS** |
| **Total** | — | **`28,579`** | **`249.09`** | **`2806.3`** | |

---

## 3. Final Design — BONUS (OVERLAPPED)

**Source run**: `final_overlapped` (tracker tag `ppa_v3_ovl_safe_final`) — PDK: `sky130A`, Flow: LibreLane 3.0.14

### 3.1 PPA Scorecard (Typical Corner `nom_tt_025C_1v80`)

| Metric | Value | Formula / Notes |
| :--- | ---: | :--- |
| **Effective Clock Period** | **`9.630 ns`** (`103.84 MHz`) | `CLOCK_PERIOD (11.00) - ws_tt (+1.370)` |
| **PPA Area** | **`1.4657 mm²`** | `stdcell (0.5152) + macros (0.9505)` *(die area excluded)* |
| **Total Power** | **`77.87 mW`** | `power__total = 0.077875 W` |
| **Reference Workload (`p6`) Cycles** | **`21,108`** | `N=64, K=3` + `N=64, K=16` |
| **Reference Workload (`p6`) Time** | **`0.2033 ms`** | `cycles × effective_clock_period` |
| **Reference Workload (`p6`) Energy** | **`15.830 µJ`** | `power × time` |

### 3.2 Area, Resources & Timing Details

| Metric | Value | Notes |
| :--- | ---: | :--- |
| **Die Area** | `2.400 mm²` (`2,400,000 µm²`) | |
| **Core Area** | `2.347 mm²` (`2,346,650 µm²`) | |
| **Standard-Cell Area** | `0.5152 mm²` (`515,218 µm²`) | `36.9%` stdcell util (`79,125` cells) |
| **SRAM Macro Area** | `0.9505 mm²` (`950,502 µm²`) | `4` OpenRAM macros (6 KB ≤ 8 KB) |
| **Sequential Cells (FFs)** | `5,544` | Post-PnR register count |
| **Total Wirelength** | `1.711 m` (`1,710,948 µm`) | |
| **Worst-Corner Setup Slack** | `-8.027 ns` | T_min = `19.03 ns` (F_max = `52.56 MHz`) |
| **Worst-Corner Hold Slack** | `+0.101 ns` | Setup/Hold vio: `5191 / 0` |
| **Max Slew / Max Cap Warnings** | `19255` / `210` | |
| **Worst IR Drop (`VPWR`)** | `1.708 mV` | Min rail = `1.7986 V` |

### 3.3 Physical Verification (Signoff)

| Check | Result | Count |
| :--- | :---: | ---: |
| **Detailed Route DRC** | PASS | `0` |
| **KLayout DRC** | PASS | `0` |
| **Magic DRC** | PASS | `0` |
| **Netgen LVS** | PASS | `0` |
| **Antenna Check** | PASS | `0` nets / `0` pins |
| **GDS XOR** | PASS | `0` |

### 3.4 Public Benchmark Breakdown (Effective Clock `9.630 ns`, Power `77.87 mW`)

| Test | Job (`N, K, M, s`) | Cycles | Time (µs) | Energy (nJ) | Status |
| :--- | :--- | ---: | ---: | ---: | :---: |
| `p1` | Job 0 (`N=16, K=3, M=1, s=0`) | `274` | `2.64` | `205.5` | **PASS** |
| `p2` | Job 0 (`N=20, K=4, M=139, s=18`) | `509` | `4.90` | `381.7` | **PASS** |
| `p3` | Job 0 (`N=32, K=13, M=193, s=22`) | `2,350` | `22.63` | `1762.4` | **PASS** |
| `p4` | Job 0 (`N=16, K=2, M=176, s=16`) | `233` | `2.24` | `174.7` | **PASS** |
| `p4` | Job 1 (`N=40, K=7, M=155, s=20`) | `2,738` | `26.37` | `2053.4` | **PASS** |
| `p4` | Job 2 (`N=16, K=3, M=1, s=0`) | `442` | `4.26` | `331.5` | **PASS** |
| `p5` | Job 0 (`N=24, K=5, M=172, s=19`) | `1,087` | `10.47` | `815.2` | **PASS** |
| `p6` | Job 0 (`N=64, K=3, M=129, s=17`) | `3,266` | `31.45` | `2449.4` | **PASS** |
| `p6` | Job 1 (`N=64, K=16, M=138, s=22`) | `17,842` | `171.83` | `13380.9` | **PASS** |
| **Total** | — | **`28,741`** | **`276.79`** | **`21554.8`** | |

---

## 4. Functional Verification

Simulator for all suites: `Icarus Verilog version 13.0 (stable)`.

### 4.1 Summary

| Suite | Variant | Clock | Jobs | Result | Total cycles | Wall time |
| :--- | :--- | ---: | ---: | :---: | ---: | ---: |
| Unit & subsystem testbenches | — | — | 11 TBs | **11/11 PASS** | — | `25.9 s` |
| RTL full-chip | BASE | `9.50 ns` | 147 | **147/147 PASS** | `550,592` | `724.7 s` |
| GLS full-chip | BASE | `9.50 ns` | 147 | **147/147 PASS** | `550,592` | `1909.9 s` |
| RTL full-chip | OVERLAPPED | `11.00 ns` | 147 | **147/147 PASS** | `614,458` | `1508.4 s` |
| GLS full-chip | OVERLAPPED | `11.00 ns` | 147 | **147/147 PASS** | `614,458` | `1380.8 s` |

RTL-level protocol monitor errors: `0` in both variants. Per-job cycle counts match between RTL and GLS in both variants.

### 4.2 Unit & subsystem testbenches

| Testbench | Time | Status | Details |
| :--- | ---: | :---: | :--- |
| `tb_pe` | `0.02s` | **PASS** | tb_pe: ALL TESTS PASSED |
| `tb_systolic_array` | `0.50s` | **PASS** | tb_systolic_array: ALL TESTS PASSED |
| `tb_input_loader` | `0.09s` | **PASS** | tb_input_loader: ALL TESTS PASSED |
| `tb_input_srams` | `0.02s` | **PASS** | tb_input_srams: ALL TESTS PASSED |
| `tb_image_reader` | `15.48s` | **PASS** | tb_image_reader: ALL TESTS PASSED |
| `tb_feeders` | `0.60s` | **PASS** | tb_feeders: ALL TESTS PASSED |
| `tb_input_to_array` | `7.46s` | **PASS** | tb_input_to_array: ALL TESTS PASSED |
| `tb_scaler` | `0.50s` | **PASS** | [tb_scaler] 3200 results checked, 0 errors -> PASS |
| `tb_output_stage` | `0.18s` | **PASS** | ALL TESTS PASSED (605 checks verified, 0 errors) |
| `tb_output_sram` | `0.02s` | **PASS** | ALL TESTS PASSED (547 checks verified, 0 errors) |
| `tb_output_streamer` | `0.99s` | **PASS** | ALL TESTS PASSED (18456 words checked, 0 errors) |

### 4.3 Full-chip regression by test suite

RTL and GLS produce identical cycle counts per job, so one table covers both.

| Suite | Jobs | BASE cycles | OVERLAPPED cycles | Result (RTL & GLS) |
| :--- | ---: | ---: | ---: | :---: |
| `p1` | 1 | `271` | `274` | **PASS** |
| `p2` | 1 | `495` | `509` | **PASS** |
| `p3` | 1 | `2,336` | `2,350` | **PASS** |
| `p4` | 3 | `3,292` | `3,413` | **PASS** |
| `p5` | 1 | `979` | `1,087` | **PASS** |
| `p6` | 2 | `21,206` | `21,108` | **PASS** |
| `b01_big_small` | 5 | `24,074` | `30,339` | **PASS** |
| `b02_sweep24` | 24 | `86,241` | `98,390` | **PASS** |
| `b03_all_sizes` | 63 | `135,725` | `158,253` | **PASS** |
| `e01_s1_max` | 1 | `432` | `432` | **PASS** |
| `e02_s1_s31` | 1 | `432` | `432` | **PASS** |
| `e03_n64_k2` | 1 | `2,979` | `2,481` | **PASS** |
| `e04_n64_k16_max` | 1 | `17,449` | `16,985` | **PASS** |
| `e05_n16_k2` | 1 | `231` | `233` | **PASS** |
| `e06_s8_s9` | 2 | `2,200` | `2,434` | **PASS** |
| `e07_n_mod4` | 3 | `18,785` | `20,736` | **PASS** |
| `e08_short_passes` | 8 | `2,943` | `3,987` | **PASS** |
| `r01_halves` | 3 | `882` | `1,107` | **PASS** |
| `r02_all_shifts` | 11 | `5,445` | `8,570` | **PASS** |
| `r03_scales` | 6 | `1,626` | `2,325` | **PASS** |
| `r04_zero_ones` | 2 | `978` | `1,237` | **PASS** |
| `s01_out_stall` | 1 | `181,367` | `183,571` | **PASS** |
| `s02_in_stall` | 1 | `8,091` | `7,162` | **PASS** |
| `s03_both` | 2 | `13,025` | `17,743` | **PASS** |
| `s04_ready_1cyc` | 2 | `19,108` | `29,300` | **PASS** |
| **Total** | **147** | **`550,592`** | **`614,458`** | **PASS** |

Full per-job tables (N, K, M, s, cycles, time) are in `rtl_tests.md`, `gls_tests.md`, `rtl_overlapped_tests.md` and `gls_overlapped_tests.md`.

---

## 5. Tuning Summary

24 PnR runs were logged between 2026-12-18 and 2026-12-20: 11 clean, 10 failed (typically on a handful of hold or antenna violations) and 3 aborted early. The approaches tried, in the order they were explored:

| Stage | What was tried | Outcome |
| :--- | :--- | :--- |
| 1. Clock-period sweep | Targets from `24 ns` down to `15 ns` on the initial flow configuration | Aggressive targets (`17–20 ns`) left hold and antenna violations; the first clean closure came at `21–22 ns` |
| 2. Hold / placement margins and global-route repair | Varied hold margins, enabled post-GRT repair, tried larger margins | Large margins caused routing congestion and thousands of extra hold buffers; moderate margins were the sweet spot |
| 3. Timing-path restructuring | Mux register, registered kernel-gate request, input hold-delay cells, scaler isolation removal, CTS balancing, area strategy 2 | Made a clean `15 ns` target possible and set up the next steps |
| 4. Cell and clock-tree choices | Allowed `_1` drive-strength cells, `clkbuf_8` CTS root, excluded slow `clkdlybuf` / `dlymetal` cells, tuned antenna margin and port diodes | About `9%` area reduction and cleaner antenna closure; slow delay cells on critical paths were avoided |
| 5. Micro-architecture refinements | `pe_noiso`, output-stage register, banked buffers (`bk24` / `bk32`), 3-stage delay, placement density `55–58%` | Clean closure down to `11 ns` and `10.5 ns` targets; area and power both reduced |
| 6. Power reduction | 8 row-level clock gates (ICGs), resizer corners limited to tt + ff, `scale_q`, `array_drain_cnt`, reset-delay root | Power dropped from about `30 mW` to about `11 mW`; clean at a `9.5 ns` target |
| 7. Memory restructuring | 3-macro ring with a 4 KB SRAM | Macro area reduced, taking total area from about `1.46 mm²` to `1.18 mm²` |
| 8. Overlapped (bonus) variant | Same flow and clock-gating improvements applied to the overlapped design at an `11 ns` target | Clean closure reached with a wider hold margin |

**Overall improvement (first clean run → final BASE):** `p6` time −34%, `p6` energy −81%, area −28%, power −71%.

---

## 6. Notes & Definitions

- **Effective clock period (`T_eff`)** = clock target − typical-corner worst setup slack. **`p6` time** = `p6` cycles × `T_eff`; **`p6` energy** = total power × `p6` time. `p6` = `N=64, K=3` + `N=64, K=16`.
- All reported figures use the typical corner `nom_tt_025C_1v80`. Setup/hold results at other corners are shown for information only.
- **Modes**: BASE = standard design; OVERLAPPED = overlapped (bonus) design.
- **Source files**: `metrics__1_.md`, `metrics_overlapped.md`, `unit_tests.md`, `rtl_tests.md`, `gls_tests.md`, `rtl_overlapped_tests.md`, `gls_overlapped_tests.md`, `tuning_log__2_.md`.