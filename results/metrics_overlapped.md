# Convolution Accelerator (`conv_accel`) — OVERLAPPED PPA & Signoff Metrics

**Source run**: `final_overlapped` (PDK: `sky130A`, Flow: LibreLane 3.0.14)

---

## 1. Official CMPG307 PPA Scorecard (Typical Corner `nom_tt_025C_1v80`)

| Grading Axis | Value | Formula / Notes |
| :--- | ---: | :--- |
| **Effective Clock Period** | **`9.630 ns`** (`103.84 MHz`) | `CLOCK_PERIOD (11.00) - ws_tt (+1.370)` |
| **PPA Area** | **`1.4657 mm²`** | `stdcell (0.5152) + macros (0.9505)` *(die area excluded)* |
| **Total Power** | **`77.87 mW`** | `power__total = 0.077875 W` |
| **Reference Workload (`p6`) Cycles** | **`21,108`** | `N=64, K=3` + `N=64, K=16` |
| **Reference Workload (`p6`) Time** | **`0.2033 ms`** | `cycles × effective_clock_period` |
| **Reference Workload (`p6`) Energy** | **`15.830 µJ`** | `power × time` |

---

## 2. Area, Resources & Timing Details

| Metric | Value | Notes |
| :--- | ---: | :--- |
| **Die Area** | `2.400 mm²` (`2,400,000 µm²`) | |
| **Core Area** | `2.347 mm²` (`2,346,650 µm²`) | |
| **Standard-Cell Area** | `0.5152 mm²` (`515,218 µm²`) | `36.9%` stdcell util (`79,125` cells) |
| **SRAM Macro Area** | `0.9505 mm²` (`950,502 µm²`) | `4` OpenRAM macros (6 KB ≤ 8 KB) |
| **Sequential Cells (FFs)** | `5,544` | Post-PnR register count |
| **Total Wirelength** | `1.711 m` (`1,710,948 µm`) | |
| **Worst-Corner Setup Slack** | `-8.027 ns` | $T_{\min}$ = `19.03 ns` ($F_{\max}$ = `52.56 MHz`) |
| **Worst-Corner Hold Slack** | `+0.101 ns` | Setup/Hold vio: `5191 / 0` |
| **Max Slew / Max Cap Warnings** | `19255` / `210` | |
| **Worst IR Drop (`VPWR`)** | `1.708 mV` | Min rail = `1.7986 V` |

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

## 4. Public Benchmark Breakdown (Effective Clock `9.630 ns`, Power `77.87 mW`)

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
