# Convolution Accelerator (`conv_accel`) — OVERLAPPED PPA & Signoff Metrics

**Source run**: `final_overlapped` (PDK: `sky130A`, Flow: LibreLane 3.0.14)

---

## 1. Official CMPG307 PPA Scorecard (Typical Corner `nom_tt_025C_1v80`)

| Grading Axis | Value | Formula / Notes |
| :--- | ---: | :--- |
| **Effective Clock Period** | **`14.804 ns`** (`67.55 MHz`) | `CLOCK_PERIOD (24.00) - ws_tt (+9.196)` |
| **PPA Area** | **`1.6402 mm²`** | `stdcell (0.6897) + macros (0.9505)` *(die area excluded)* |
| **Total Power** | **`32.95 mW`** | `power__total = 0.032954 W` |
| **Reference Workload (`p6`) Cycles** | **`21,102`** | `N=64, K=3` + `N=64, K=16` |
| **Reference Workload (`p6`) Time** | **`0.3124 ms`** | `cycles × effective_clock_period` |
| **Reference Workload (`p6`) Energy** | **`10.295 µJ`** | `power × time` |

---

## 2. Area, Resources & Timing Details

| Metric | Value | Notes |
| :--- | ---: | :--- |
| **Die Area** | `2.400 mm²` (`2,400,000 µm²`) | |
| **Core Area** | `2.347 mm²` (`2,346,650 µm²`) | |
| **Standard-Cell Area** | `0.6897 mm²` (`689,676 µm²`) | `49.4%` stdcell util (`76,577` cells) |
| **SRAM Macro Area** | `0.9505 mm²` (`950,502 µm²`) | `4` OpenRAM macros (6 KB ≤ 8 KB) |
| **Sequential Cells (FFs)** | `5,354` | Post-PnR register count |
| **Total Wirelength** | `2.059 m` (`2,058,636 µm`) | |
| **Worst-Corner Setup Slack** | `-2.688 ns` | $T_{\min}$ = `26.69 ns` ($F_{\max}$ = `37.47 MHz`) |
| **Worst-Corner Hold Slack** | `+0.042 ns` | Setup/Hold vio: `26 / 0` |
| **Max Slew / Max Cap Warnings** | `19218` / `164` | |
| **Worst IR Drop (`VPWR`)** | `1.318 mV` | Min rail = `1.7987 V` |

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

## 4. Public Benchmark Breakdown (Effective Clock `14.804 ns`, Power `32.95 mW`)

| Test | Job (`N, K, M, s`) | Cycles | Time (µs) | Energy (nJ) | Status |
| :--- | :--- | ---: | ---: | ---: | :---: |
| `p1` | Job 0 (`N=16, K=3, M=1, s=0`) | `272` | `4.03` | `132.7` | **PASS** |
| `p2` | Job 0 (`N=20, K=4, M=139, s=18`) | `507` | `7.51` | `247.3` | **PASS** |
| `p3` | Job 0 (`N=32, K=13, M=193, s=22`) | `2,348` | `34.76` | `1145.5` | **PASS** |
| `p4` | Job 0 (`N=16, K=2, M=176, s=16`) | `231` | `3.42` | `112.7` | **PASS** |
| `p4` | Job 1 (`N=40, K=7, M=155, s=20`) | `2,736` | `40.50` | `1334.8` | **PASS** |
| `p4` | Job 2 (`N=16, K=3, M=1, s=0`) | `438` | `6.48` | `213.7` | **PASS** |
| `p5` | Job 0 (`N=24, K=5, M=172, s=19`) | `1,086` | `16.08` | `529.8` | **PASS** |
| `p6` | Job 0 (`N=64, K=3, M=129, s=17`) | `3,264` | `48.32` | `1592.3` | **PASS** |
| `p6` | Job 1 (`N=64, K=16, M=138, s=22`) | `17,838` | `264.08` | `8702.3` | **PASS** |
| **Total** | — | **`28,720`** | **`425.17`** | **`14011.1`** | |
