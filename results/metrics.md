# Convolution Accelerator (`conv_accel`) — BASE PPA & Signoff Metrics

**Source run**: `final` (PDK: `sky130A`, Flow: LibreLane 3.0.14)

---

## 1. Official CMPG307 PPA Scorecard (Typical Corner `nom_tt_025C_1v80`)

| Grading Axis | Value | Formula / Notes |
| :--- | ---: | :--- |
| **Effective Clock Period** | **`14.442 ns`** (`69.24 MHz`) | `CLOCK_PERIOD (20.00) - ws_tt (+5.558)` |
| **PPA Area** | **`1.6333 mm²`** | `stdcell (0.6828) + macros (0.9505)` *(die area excluded)* |
| **Total Power** | **`50.07 mW`** | `power__total = 0.050072 W` |
| **Reference Workload (`p6`) Cycles** | **`20,247`** | `N=64, K=3` + `N=64, K=16` |
| **Reference Workload (`p6`) Time** | **`0.2924 ms`** | `cycles × effective_clock_period` |
| **Reference Workload (`p6`) Energy** | **`14.641 µJ`** | `power × time` |

---

## 2. Area, Resources & Timing Details

| Metric | Value | Notes |
| :--- | ---: | :--- |
| **Die Area** | `2.400 mm²` (`2,400,000 µm²`) | |
| **Core Area** | `2.347 mm²` (`2,346,650 µm²`) | |
| **Standard-Cell Area** | `0.6828 mm²` (`682,846 µm²`) | `48.9%` stdcell util (`76,110` cells) |
| **SRAM Macro Area** | `0.9505 mm²` (`950,502 µm²`) | `4` OpenRAM macros (6 KB ≤ 8 KB) |
| **Sequential Cells (FFs)** | `5,276` | Post-PnR register count |
| **Total Wirelength** | `2.025 m` (`2,024,666 µm`) | |
| **Worst-Corner Setup Slack** | `-2.177 ns` | $T_{\min}$ = `22.18 ns` ($F_{\max}$ = `45.09 MHz`) |
| **Worst-Corner Hold Slack** | `-0.669 ns` | Setup/Hold vio: `980 / 99` |
| **Max Slew / Max Cap Warnings** | `18746` / `148` | |
| **Worst IR Drop (`VPWR`)** | `1.137 mV` | Min rail = `1.7989 V` |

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

## 4. Public Benchmark Breakdown (Effective Clock `14.442 ns`, Power `50.07 mW`)

| Test | Job (`N, K, M, s`) | Cycles | Time (µs) | Energy (nJ) | Status |
| :--- | :--- | ---: | ---: | ---: | :---: |
| `p1` | Job 0 (`N=16, K=3, M=1, s=0`) | `272` | `3.93` | `196.7` | **PASS** |
| `p2` | Job 0 (`N=20, K=4, M=139, s=18`) | `507` | `7.32` | `366.6` | **PASS** |
| `p3` | Job 0 (`N=32, K=13, M=193, s=22`) | `2,348` | `33.91` | `1697.9` | **PASS** |
| `p4` | Job 0 (`N=16, K=2, M=176, s=16`) | `231` | `3.34` | `167.0` | **PASS** |
| `p4` | Job 1 (`N=40, K=7, M=155, s=20`) | `2,736` | `39.51` | `1978.4` | **PASS** |
| `p4` | Job 2 (`N=16, K=3, M=1, s=0`) | `272` | `3.93` | `196.7` | **PASS** |
| `p5` | Job 0 (`N=24, K=5, M=172, s=19`) | `1,086` | `15.68` | `785.3` | **PASS** |
| `p6` | Job 0 (`N=64, K=3, M=129, s=17`) | `3,264` | `47.14` | `2360.2` | **PASS** |
| `p6` | Job 1 (`N=64, K=16, M=138, s=22`) | `16,983` | `245.26` | `12280.6` | **PASS** |
| **Total** | — | **`27,699`** | **`400.02`** | **`20029.4`** | |
