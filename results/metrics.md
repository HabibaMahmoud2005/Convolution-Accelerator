# Convolution Accelerator (`conv_accel`) — BASE PPA & Signoff Metrics

**Source run**: `final` (PDK: `sky130A`, Flow: LibreLane 3.0.14)

---

## 1. Official CMPG307 PPA Scorecard (Typical Corner `nom_tt_025C_1v80`)

| Grading Axis | Value | Formula / Notes |
| :--- | ---: | :--- |
| **Effective Clock Period** | **`8.716 ns`** (`114.73 MHz`) | `CLOCK_PERIOD (9.50) - ws_tt (+0.784)` |
| **PPA Area** | **`1.1778 mm²`** | `stdcell (0.5119) + macros (0.6660)` *(die area excluded)* |
| **Total Power** | **`11.27 mW`** | `power__total = 0.011266 W` |
| **Reference Workload (`p6`) Cycles** | **`21,206`** | `N=64, K=3` + `N=64, K=16` |
| **Reference Workload (`p6`) Time** | **`0.1848 ms`** | `cycles × effective_clock_period` |
| **Reference Workload (`p6`) Energy** | **`2.082 µJ`** | `power × time` |

---

## 2. Area, Resources & Timing Details

| Metric | Value | Notes |
| :--- | ---: | :--- |
| **Die Area** | `2.400 mm²` (`2,400,000 µm²`) | |
| **Core Area** | `2.347 mm²` (`2,346,650 µm²`) | |
| **Standard-Cell Area** | `0.5119 mm²` (`511,876 µm²`) | `30.5%` stdcell util (`83,001` cells) |
| **SRAM Macro Area** | `0.6660 mm²` (`665,964 µm²`) | `3` OpenRAM macros (6 KB ≤ 8 KB) |
| **Sequential Cells (FFs)** | `5,458` | Post-PnR register count |
| **Total Wirelength** | `1.575 m` (`1,574,921 µm`) | |
| **Worst-Corner Setup Slack** | `-8.289 ns` | $T_{\min}$ = `17.79 ns` ($F_{\max}$ = `56.22 MHz`) |
| **Worst-Corner Hold Slack** | `+0.136 ns` | Setup/Hold vio: `8576 / 0` |
| **Max Slew / Max Cap Warnings** | `19044` / `154` | |
| **Worst IR Drop (`VPWR`)** | `0.953 mV` | Min rail = `1.7991 V` |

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

## 4. Public Benchmark Breakdown (Effective Clock `8.716 ns`, Power `11.27 mW`)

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
