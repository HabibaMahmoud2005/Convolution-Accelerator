# Convolution Accelerator (`conv_accel`) — BASE PPA & Signoff Metrics

**Source run**: `final` (PDK: `sky130A`, Flow: LibreLane 3.0.14)

---

## 1. Official CMPG307 PPA Scorecard (Typical Corner `nom_tt_025C_1v80`)

| Grading Axis | Value | Formula / Notes |
| :--- | ---: | :--- |
| **Effective Clock Period** | **`8.684 ns`** (`115.15 MHz`) | `CLOCK_PERIOD (9.50) - ws_tt (+0.816)` |
| **PPA Area** | **`1.4587 mm²`** | `stdcell (0.5082) + macros (0.9505)` *(die area excluded)* |
| **Total Power** | **`11.67 mW`** | `power__total = 0.011668 W` |
| **Reference Workload (`p6`) Cycles** | **`20,251`** | `N=64, K=3` + `N=64, K=16` |
| **Reference Workload (`p6`) Time** | **`0.1759 ms`** | `cycles × effective_clock_period` |
| **Reference Workload (`p6`) Energy** | **`2.052 µJ`** | `power × time` |

---

## 2. Area, Resources & Timing Details

| Metric | Value | Notes |
| :--- | ---: | :--- |
| **Die Area** | `2.400 mm²` (`2,400,000 µm²`) | |
| **Core Area** | `2.347 mm²` (`2,346,650 µm²`) | |
| **Standard-Cell Area** | `0.5082 mm²` (`508,172 µm²`) | `36.4%` stdcell util (`77,744` cells) |
| **SRAM Macro Area** | `0.9505 mm²` (`950,502 µm²`) | `4` OpenRAM macros (6 KB ≤ 8 KB) |
| **Sequential Cells (FFs)** | `5,465` | Post-PnR register count |
| **Total Wirelength** | `1.667 m` (`1,667,377 µm`) | |
| **Worst-Corner Setup Slack** | `-7.459 ns` | $T_{\min}$ = `16.96 ns` ($F_{\max}$ = `58.97 MHz`) |
| **Worst-Corner Hold Slack** | `+0.038 ns` | Setup/Hold vio: `5330 / 0` |
| **Max Slew / Max Cap Warnings** | `18969` / `194` | |
| **Worst IR Drop (`VPWR`)** | `0.802 mV` | Min rail = `1.7992 V` |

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

## 4. Public Benchmark Breakdown (Effective Clock `8.684 ns`, Power `11.67 mW`)

| Test | Job (`N, K, M, s`) | Cycles | Time (µs) | Energy (nJ) | Status |
| :--- | :--- | ---: | ---: | ---: | :---: |
| `p1` | Job 0 (`N=16, K=3, M=1, s=0`) | `274` | `2.38` | `27.8` | **PASS** |
| `p2` | Job 0 (`N=20, K=4, M=139, s=18`) | `509` | `4.42` | `51.6` | **PASS** |
| `p3` | Job 0 (`N=32, K=13, M=193, s=22`) | `2,350` | `20.41` | `238.1` | **PASS** |
| `p4` | Job 0 (`N=16, K=2, M=176, s=16`) | `233` | `2.02` | `23.6` | **PASS** |
| `p4` | Job 1 (`N=40, K=7, M=155, s=20`) | `2,738` | `23.78` | `277.4` | **PASS** |
| `p4` | Job 2 (`N=16, K=3, M=1, s=0`) | `274` | `2.38` | `27.8` | **PASS** |
| `p5` | Job 0 (`N=24, K=5, M=172, s=19`) | `1,087` | `9.44` | `110.1` | **PASS** |
| `p6` | Job 0 (`N=64, K=3, M=129, s=17`) | `3,266` | `28.36` | `330.9` | **PASS** |
| `p6` | Job 1 (`N=64, K=16, M=138, s=22`) | `16,985` | `147.50` | `1721.1` | **PASS** |
| **Total** | — | **`27,716`** | **`240.69`** | **`2808.4`** | |
