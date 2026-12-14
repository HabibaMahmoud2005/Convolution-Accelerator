# Convolution Accelerator (`conv_accel`) — Design Document

**Course**: CMPG307 — VLSI Design (Fall 2026)  
**Target PDK & Flow**: `sky130A` (`sky130_fd_sc_hd` + `sky130_sram_macros`), LibreLane 3.0.14, Verilog-2005

---

## 1. Architecture Overview

`conv_accel` accelerates 2D unsigned 8-bit unflipped convolution (stride 1, no padding) for image size $N \in [16, 64]$ and kernel size $K \in [2, 16]$, producing $S \times S$ outputs ($S = N - K + 1$) scaled, rounded half-up, and clamped to $[0, 255]$:

$$y_{r,c} = \min\!\left(\left\lfloor \frac{\text{acc}_{r,c} \cdot M + 2^{s-1}}{2^s} \right\rfloor,\ 255\right)$$

### Dataflow Pipeline

```
in_data[31:0] ──▶ input_loader ──┬──▶ kernel_sram (1 KB) ──▶ kernel_feeder (8x kernel_gate) ──┐
                                 │                                                             ▼
                                 └──▶ image_sram (4 KB)  ──▶ image_reader + row_feeder ──▶ systolic_array (8×8 OS PEs)
                                                                                               │ bus_out[191:0]
out_data[31:0] ◀── output_streamer ◀── output_sram (1 KB) ◀── output_stage (mux_director + 4× scaler + 4× shifter)
```

### Key Architectural Choices
- **8×8 Output-Stationary Systolic Array (`pe.v`, `systolic_array.v`)**:
  - 64 identical PEs, each with a 24-bit accumulator (max $16^2 \times 255^2 = \text{0xFE0100} < 2^{24}$, leaving `8'hFF` in bits `[23:16]` as an unambiguous tag for kernel packets vs. drained output sums on the shared 24-bit vertical bus).
  - Each PE carries a 4-bit self-timed **Director** counter seeded by `kernel_gate` (`1, 3, 5, 7, 1, 3, 5, 7`) so PEs automatically drain their finished sums down the vertical bus without any global drain control fanout.
- **No Mid-Pass Stalls (Option B)**:
  - Before starting any pass of output block `br`, `controller.v` waits until ping-pong output SRAM half `br % 2` has been released by `output_streamer` (`blk_done`). Once a pass starts, `systolic_array`, `image_reader`, `row_feeder`, `kernel_feeder`, and `output_stage` run at full throughput without stalls (`pipe_en = 1'b1`).
- **Fixed Dual-Port Image Read Schedule (`image_reader.v`)**:
  - Every image row is stored word-aligned in `image_sram` (16 words/row stride; Unit 0 = rows `0..31`, Unit 1 = rows `32..63`).
  - Tile column stride $L = \lceil(\text{sc} + K - 1)/4\rceil \cdot 4$ is always a multiple of 4 and $C_0$ is a multiple of 8, so **Port A always serves rows `0..3`** and **Port B always serves rows `4..7`** — guaranteeing $\le 2$ image SRAM reads/cycle by construction with zero arbiter.
- **Timed Kernel Fetch (`kernel_feeder.v`)**:
  - Uses `kernel_gate.pop_next` lookahead to issue exact $\lceil K^2/4 \rceil$ reads from `kernel_sram` with zero prefetch FIFO, followed by a 2-cycle/column skew chain (`2*c`).
- **4-Lane Output Pipeline & Ping-Pong Output SRAM (`output_stage.v`, `output_sram.v`, `output_streamer.v`)**:
  - `mux_director` (5-bit Director) multiplexes the 8 systolic columns into 4 lanes (`cols 0..3` then `cols 4..7`), feeding 4 parallel `scaler` (24×8→33-bit with exact `.5` round-half-up bias) + `shifter` (right-shift + 8-bit saturation) pipelines.
  - `output_sram` stores two 8-row halves in a single 1 KB macro; `output_streamer` repacks rows into dense 32-bit words through a 3-entry output FIFO supporting arbitrary `out_ready` backpressure.

---

## 2. SRAM Budget & Macro Inventory

Total on-chip SRAM is **6 KB** (well within the **8 KB** specification limit):

| Instance | PDK Macro | Capacity | Organization | Role |
| :--- | :--- | :---: | :--- | :--- |
| `u_ksram.u_sram` | `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | `256 × 32` | Kernel weights (Port 0 write, Port 1 read) |
| `u_isram.u_sram0` | `sky130_sram_2kbyte_1rw1r_32x512_8` | 2 KB | `512 × 32` | Image rows `0..31` (row-aligned, 16 words/row) |
| `u_isram.u_sram1` | `sky130_sram_2kbyte_1rw1r_32x512_8` | 2 KB | `512 × 32` | Image rows `32..63` (row-aligned, 16 words/row) |
| `u_osram.u_sram` | `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | `256 × 32` | Ping-pong output buffer (2 halves × 8 rows) |
| **Total** | **4 OpenRAM macros** | **6 KB** | — | **≤ 8 KB spec limit** |

---

## 3. Synthesis & Post-PnR Flip-Flop / Cell Summary

From Yosys synthesis (`06-yosys-synthesis/reports/stat.rpt`) and post-PnR signoff (`final/metrics.json`):

| Category | Count | Area (µm²) | Notes |
| :--- | ---: | ---: | :--- |
| **Sequential Cells (FFs)** | **4,992** | `130,670` | `4,377 dfrtp_2` + `516 dfstp_2` + `99 dfxtp_2` (25.8% of synth area) |
| **Synthesized Stdcells (pre-PnR)** | `44,377` | `507,275` | Flattened across 17 RTL modules (`rtl/files.f`) |
| **Post-PnR Stdcells (excl. fill)** | `70,522` | `619,996` | Includes CTS, hold/setup buffers, tap & antenna cells |
| **SRAM Macros** | `4` | `950,502` | `2× 1 KB` (`479.8 × 397.5 µm`) + `2× 2 KB` (`683.1 × 416.5 µm`) |

*Primary sequential storage breakdown*:
- `systolic_array` (64 PEs × ~60 FFs: 24b `acc`, 24b `down_pass`, 8b `x_out`, 4b `director`) ≈ **3,840 FFs**
- `row_feeder` (8 × 32b shift lanes) + `image_reader` (delay lines & counters) ≈ **370 FFs**
- `output_stage` (`4× scaler` 33b + `4× shifter` 8b + `mux_director`) + `output_streamer` (3×33b FIFO + carry) ≈ **320 FFs**
- `kernel_feeder` + `8× kernel_gate` + `input_loader` + `controller` ≈ **460 FFs**

---

## 4. Physical Implementation (PPA & Signoff)

**Final Run**: `final/` (copied from `config/runs/RUN_2026-12-09_13-58-26/final`, `sky130A`, LibreLane 3.0.14)

| Metric | Value | Notes |
| :--- | ---: | :--- |
| **Die Area** | **2.400 mm²** (`2,400,000 µm²`) | `1600 × 1500 µm`, 4 corner macros (`25 µm` halo) |
| **Core Area** | `2.347 mm²` (`2,346,650 µm²`) | `66.9%` total util (`44.4%` stdcell util) |
| **Clock Period ($T_{\text{clk}}$)** | **24.00 ns** (**41.67 MHz**) | Clean across all 9 corners |
| **Worst-Corner Setup Slack (`max_ss_100C_1v60`)** | **+0.877 ns** | Effective $F_{\max}$ = **43.25 MHz** ($T_{\min} = 23.12\text{ ns}$) |
| **Typical-Corner Setup Slack (`nom_tt_025C_1v80`)** | **+9.684 ns** | Typical $F_{\max}$ = **69.85 MHz** ($T_{\min} = 14.32\text{ ns}$) |
| **Worst-Corner Hold Slack (`max_ff_n40C_1v95`)** | **+0.093 ns** | **0** setup / **0** hold violations across all 9 corners |
| **Total Power (`nom_tt_025C_1v80` @ 24 ns)** | **30.81 mW** | `23.44 mW` internal · `7.31 mW` switching · `55.73 µW` leakage |
| **Worst IR Drop (`VPWR`)** | `0.789 mV` | `1.7992 V` min rail / `1.80 V`, **0** PG violations |
| **Total Wirelength** | `1.789 m` | `1,788,841 µm` |
| **Detailed Route DRC / KLayout DRC** | **0 / 0** | Clean |
| **Netgen LVS** | **0 errors** | Circuits match uniquely (`53,626` devices, `53,863` nets) |
| **Antenna Violations** | **0 nets / 0 pins** | Clean |

### Library & Signoff Notes
1. **Patched OpenRAM `.lib` files (`config/lib/*.lib`)**: Per the project handout, copies of `sky130_sram_1kbyte_1rw1r_32x256_8_TT_1p8V_25C.lib` and `sky130_sram_2kbyte_1rw1r_32x512_8_TT_1p8V_25C.lib` were placed in `config/lib/` with `max_transition` relaxed from `0.04` to `0.5` on `addr0`, `addr1`, and `wmask0` to avoid OpenRAM's overly strict slew characterization warnings.
2. **Magic DRC vs. KLayout DRC on OpenRAM GDS**: KLayout DRC passed with **0 errors**, detailed routing passed with **0 DRCs**, LVS passed with **0 errors**, and antenna checks passed with **0 violations**. Magic DRC flagged internal OpenRAM SRAM bitcell GDS geometry when flattening full macro GDS; `config/config.json` includes `"MAGIC_DRC_USE_GDS": false` so Magic checks against SRAM LEF abstracts on subsequent runs.

---

## 5. Verification Summary

All verification runs are reproducible via `python3 scripts/test_and_report.py` (see `COMMANDS.md`):

- **Unit & Subsystem Testbenches**: **10 / 10 PASSED** (`tb_pe`, `tb_systolic_array`, `tb_input_loader`, `tb_input_srams`, `tb_image_reader` [3,840 passes], `tb_feeders` [120 configs], `tb_input_to_array`, `tb_output_stage` [567 checks incl. exact `.5` ties], `tb_output_sram` [547 checks], `tb_output_streamer` [18,456 words]).
- **Full-Chip RTL + Protocol Monitor (`tb_conv_accel` + `tb_top_monitor`)**: **76 / 76 jobs PASSED** across `tests/public` (6 tests / 9 jobs) and `tests/mine` (17 stress tests / 67 jobs covering `S=1`, `N=64/K=16`, `s=31` 33-bit rounding, 90% backpressure, and 24-job back-to-back sweeps without reset), with **0 interface errors** and **0 monitor errors**.
- **Gate-Level Simulation (GLS)** on `final/nl/conv_accel.nl.v`: **6 / 6 public tests (9 / 9 jobs) PASSED** with **0 interface errors** and exact cycle-for-cycle match to RTL:

| Test | Job (`N, K, M, s`) | RTL Cycles | GLS Cycles | Real Time (@ 24 ns) | Est. Energy (@ 30.81 mW) | Result |
| :--- | :--- | ---: | ---: | ---: | ---: | :---: |
| `p1` | `16, 3, 1, 0` | 339 | 339 | `8.14 µs` | `250.6 nJ` | **PASS** |
| `p2` | `20, 4, 139, 18` | 744 | 744 | `17.86 µs` | `550.1 nJ` | **PASS** |
| `p3` | `32, 13, 193, 22` | 2,798 | 2,798 | `67.15 µs` | `2,068.6 nJ` | **PASS** |
| `p4` | `16,2` / `40,7` / `16,3` | 298 / 3,720 / 339 | 298 / 3,720 / 339 | `7.15 / 89.28 / 8.14 µs` | `3,221.2 nJ` | **PASS** |
| `p5` | `24, 5, 172, 19` (stalls) | 1,121 | 1,121 | `26.90 µs` | `828.8 nJ` | **PASS** |
| `p6` | `64,3` / `64,16` | 5,223 / 20,552 | 5,223 / 20,552 | `125.35 / 493.25 µs` | `19,056.1 nJ` | **PASS** |
| **Total** | **9 jobs** | **35,134** | **35,134** | **843.22 µs** | **25,975.5 nJ** | **PASS** |

---

## 6. Team Contributions

- **Core Array & Cycle Simulator**: `pe.v`, `systolic_array.v`, `simulator.html` (cycle-accurate hardware model + `.in`/`.exp` verification UI).
- **Subteam 1 (Input Stream → Systolic Array)**: `input_loader.v`, `kernel_sram.v`, `image_sram.v`, `image_reader.v`, `row_feeder.v`, `kernel_gate.v`, `kernel_feeder.v`, plus unit & integration testbenches (`tb_input_loader`, `tb_input_srams`, `tb_image_reader`, `tb_feeders`, `tb_input_to_array`).
- **Subteam 2 (Systolic Array → Output Stream)**: `mux_director.v`, `scaler.v`, `shifter.v`, `output_stage.v`, `output_sram.v`, `output_streamer.v`, plus unit testbenches (`tb_output_stage`, `tb_output_sram`, `tb_output_streamer`).
- **Shared Integration, Physical Flow & Verification**: `controller.v`, `conv_accel.v`, `tb_top_monitor.v`, `scripts/gen_tests.sh`, `scripts/test_and_report.py`, `config/config.json`, `config/lib/*.lib`, LibreLane 3.0.14 PnR/signoff, GLS, and `docs/design.md`.
