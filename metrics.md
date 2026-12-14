# Convolution Accelerator (`conv_accel`) — Run & Evaluation Metrics

**Source run**: `final` (PDK: `sky130A`, Flow: LibreLane 3.0.14)

---

## 1. Area & Resources

| Metric | Value | Notes |
| :--- | ---: | :--- |
| **Die Area** | **2.400 mm²** (`2,400,000 µm²`) | `1600 × 1500 µm` |
| **Core Area** | `2.347 mm²` (`2,346,650 µm²`) | |
| **Standard-Cell Area** | `0.620 mm²` (`619,996 µm²`) | `44.4%` stdcell utilization |
| **SRAM Macro Area** | `0.951 mm²` (`950,502 µm²`) | 4 OpenRAM macros (**6 KB <= 8 KB limit**) |
| **Total Utilization** | `66.9%` | `70,522` stdcells + `4` macros |
| **Sequential Cells (FFs)** | `4,992` | Register count (post-PnR) |
| **Total Wirelength** | `1.789 m` (`1,788,841 µm`) | Detailed routing |

**SRAM Breakdown (6 KB total <= 8 KB budget)**:
- `u_ksram.u_sram`: 1× `sky130_sram_1kbyte_1rw1r_32x256_8` (1 KB)
- `u_isram.u_sram0`, `u_isram.u_sram1`: 2× `sky130_sram_2kbyte_1rw1r_32x512_8` (4 KB)
- `u_osram.u_sram`: 1× `sky130_sram_1kbyte_1rw1r_32x256_8` (1 KB)

---

## 2. Clock & Timing (Post-PnR Multi-Corner STA)

| Metric | Value | Notes |
| :--- | ---: | :--- |
| **Signoff Clock Period ($T_{\text{clk}}$)** | **24.00 ns** (`41.67 MHz`) | All 9 corners clean |
| **Worst-Corner Setup Slack (`max_ss_100C_1v60`)** | **+0.877 ns** | Effective $T_{\min}$ = `23.12 ns` ($F_{\max}$ = **43.25 MHz**) |
| **Typical-Corner Setup Slack (`nom_tt_025C_1v80`)** | **+9.684 ns** | Typical $T_{\min}$ = `14.32 ns` ($F_{\max}$ = **69.85 MHz**) |
| **Worst-Corner Hold Slack (`max_ff_n40C_1v95`)** | **+0.093 ns** | Clean across all 9 corners |
| **Setup / Hold Violations** | **0 / 0** | TNS = `0.0 ns` |
| **Worst Clock Skew (Setup / Hold)** | `0.604 ns` / `-0.862 ns` | |

---

## 3. Power Consumption & IR Drop (`nom_tt_025C_1v80` @ 24 ns)

| Metric | Value | Share / Notes |
| :--- | ---: | :--- |
| **Total Power** | **30.81 mW** | `0.030805 W` |
| **Internal Power** | `23.44 mW` | `76.1%` |
| **Switching Power** | `7.31 mW` | `23.7%` |
| **Leakage Power** | `55.73 µW` | `0.18%` |
| **Worst IR Drop (`VPWR`)** | `0.789 mV` | Worst rail = `1.7992 V` / `1.80 V` (`0` PG violations) |

---

## 4. Physical Verification (Signoff)

| Check | Result | Count |
| :--- | :---: | ---: |
| **Detailed Route DRC** | PASS | `0` |
| **KLayout DRC** | PASS | `0` |
| **Netgen LVS** | PASS | `0` (circuits match uniquely) |
| **Antenna Check** | PASS | `0` nets / `0` pins |
| **Magic DRC** | Note* | `16,405,983` *(OpenRAM bitcell GDS; set `MAGIC_DRC_USE_GDS: false` for LEF-abstract signoff)* |

---

## 5. Benchmark Performance & Energy (RTL & GLS @ `24 ns`, `30.81 mW`)

| Test | Job (`N, K, M, s`) | Cycles | Real Time (µs) | Est. Energy (nJ) | Status |
| :--- | :--- | ---: | ---: | ---: | :---: |
| `p1` | Job 0 (`N=16, K=3, M=1, s=0`) | `339` | `8.14` | `250.6` | **PASS** |
| `p2` | Job 0 (`N=20, K=4, M=139, s=18`) | `744` | `17.86` | `550.1` | **PASS** |
| `p3` | Job 0 (`N=32, K=13, M=193, s=22`) | `2,798` | `67.15` | `2068.6` | **PASS** |
| `p4` | Job 0 (`N=16, K=2, M=176, s=16`) | `298` | `7.15` | `220.3` | **PASS** |
| `p4` | Job 1 (`N=40, K=7, M=155, s=20`) | `3,720` | `89.28` | `2750.3` | **PASS** |
| `p4` | Job 2 (`N=16, K=3, M=1, s=0`) | `339` | `8.14` | `250.6` | **PASS** |
| `p5` | Job 0 (`N=24, K=5, M=172, s=19`) | `1,121` | `26.90` | `828.8` | **PASS** |
| `p6` | Job 0 (`N=64, K=3, M=129, s=17`) | `5,223` | `125.35` | `3861.5` | **PASS** |
| `p6` | Job 1 (`N=64, K=16, M=138, s=22`) | `20,552` | `493.25` | `15194.6` | **PASS** |
| **Total (6 tests / 9 jobs)** | — | **`35,134`** | **`843.22`** | **`25975.5`** | **PASS** |
