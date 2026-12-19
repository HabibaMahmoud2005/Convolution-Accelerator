# Convolution Accelerator (`conv_accel`) — BASE PPA & Signoff Metrics

**Source run**: `final` (PDK: `sky130A`, Flow: LibreLane 3.0.14)

---

## 1. Official CMPG307 PPA Scorecard (Typical Corner `nom_tt_025C_1v80`)

| Grading Axis | Value | Formula / Notes |
| :--- | ---: | :--- |
| **Effective Clock Period** | **`10.305 ns`** (`97.04 MHz`) | `CLOCK_PERIOD (15.00) - ws_tt (+4.695)` |
| **PPA Area** | **`1.6271 mm²`** | `stdcell (0.6766) + macros (0.9505)` *(die area excluded)* |
| **Total Power** | **`49.67 mW`** | `power__total = 0.049668 W` |
| **Reference Workload (`p6`) Cycles** | **`20,249`** | `N=64, K=3` + `N=64, K=16` |
| **Reference Workload (`p6`) Time** | **`0.2087 ms`** | `cycles × effective_clock_period` |
| **Reference Workload (`p6`) Energy** | **`10.364 µJ`** | `power × time` |

---

## 2. Area, Resources & Timing Details

| Metric | Value | Notes |
| :--- | ---: | :--- |
| **Die Area** | `2.400 mm²` (`2,400,000 µm²`) | |
| **Core Area** | `2.347 mm²` (`2,346,650 µm²`) | |
| **Standard-Cell Area** | `0.6766 mm²` (`676,579 µm²`) | `48.5%` stdcell util (`75,551` cells) |
| **SRAM Macro Area** | `0.9505 mm²` (`950,502 µm²`) | `4` OpenRAM macros (6 KB ≤ 8 KB) |
| **Sequential Cells (FFs)** | `5,381` | Post-PnR register count |
| **Total Wirelength** | `1.875 m` (`1,875,379 µm`) | |
| **Worst-Corner Setup Slack** | `-1.679 ns` | $T_{\min}$ = `16.68 ns` ($F_{\max}$ = `59.96 MHz`) |
| **Worst-Corner Hold Slack** | `+0.031 ns` | Setup/Hold vio: `738 / 0` |
| **Max Slew / Max Cap Warnings** | `12709` / `141` | |
| **Worst IR Drop (`VPWR`)** | `0.924 mV` | Min rail = `1.7991 V` |

---

## 3. Physical Verification (Signoff)

| Check | Result | Count |
| :--- | :---: | ---: |
| **Detailed Route DRC** | PASS | `0` |
| **KLayout DRC** | PASS | `0` |
| **Magic DRC** | PASS | `0` |
| **Netgen LVS** | PASS | `0` |
| **Antenna Check** | PASS | `0` nets / `0` pins |
| **GDS XOR** | PASS | `0` |

---

## 4. Public Benchmark Breakdown (Effective Clock `10.305 ns`, Power `49.67 mW`)

| Test | Job (`N, K, M, s`) | Cycles | Time (µs) | Energy (nJ) | Status |
| :--- | :--- | ---: | ---: | ---: | :---: |
| `p1` | Job 0 (`N=16, K=3, M=1, s=0`) | `273` | `2.81` | `139.7` | **PASS** |
| `p2` | Job 0 (`N=20, K=4, M=139, s=18`) | `508` | `5.23` | `260.0` | **PASS** |
| `p3` | Job 0 (`N=32, K=13, M=193, s=22`) | `2,349` | `24.21` | `1202.3` | **PASS** |
| `p4` | Job 0 (`N=16, K=2, M=176, s=16`) | `232` | `2.39` | `118.7` | **PASS** |
| `p4` | Job 1 (`N=40, K=7, M=155, s=20`) | `2,737` | `28.20` | `1400.8` | **PASS** |
| `p4` | Job 2 (`N=16, K=3, M=1, s=0`) | `273` | `2.81` | `139.7` | **PASS** |
| `p5` | Job 0 (`N=24, K=5, M=172, s=19`) | `1,086` | `11.19` | `555.8` | **PASS** |
| `p6` | Job 0 (`N=64, K=3, M=129, s=17`) | `3,265` | `33.64` | `1671.1` | **PASS** |
| `p6` | Job 1 (`N=64, K=16, M=138, s=22`) | `16,984` | `175.01` | `8692.7` | **PASS** |
| **Total** | — | **`27,707`** | **`285.51`** | **`14180.8`** | |
