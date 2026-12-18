# Convolution Accelerator (`conv_accel`) — Design Document

**Course**: CMPG307 — VLSI Design (Fall 2026)  
**Target PDK & Flow**: `sky130A` (`sky130_fd_sc_hd` + `sky130_sram_macros`), LibreLane 3.0.14, Verilog-2005  
**Companion Architecture & Study Docs**: [`docs/architecture/base_design.md`](architecture/base_design.md) · [`docs/architecture/optimizations.md`](architecture/optimizations.md) · [`docs/architecture/overlapped_design.md`](architecture/overlapped_design.md) · [`docs/journey/index.html`](journey/index.html)

---

## 1. Architecture & Design Decisions

`conv_accel` accelerates 2D unsigned 8-bit unflipped convolution (stride 1, no padding) for $N \in [16, 64]$ and $K \in [2, 16]$, producing $S \times S$ outputs ($S = N - K + 1$) rescaled, rounded half-up, and clamped to $[0, 255]$:

$$y_{r,c} = \min\!\left(\left\lfloor \frac{\text{acc}_{r,c} \cdot M + 2^{s-1}}{2^s} \right\rfloor,\ 255\right)$$

### System Pipeline

```
in_data[31:0] ─▶ input_loader ─┬─▶ kernel_sram (1 KB) ─▶ kernel_feeder (8× kernel_gate) ─┐
                               │                                                         ▼
                               └─▶ image_sram (4 KB)  ─▶ image_reader + row_feeder ─▶ systolic_array (8×8 OS PEs)
                                                                                         │ bus_out[191:0]
out_data[31:0] ◀─ output_streamer ◀─ output_sram (1 KB) ◀─ output_stage (mux_director + 4× scaler + 4× shifter)
```

### Key Architectural Decisions & Numbers Behind Them

1. **Output-Stationary (OS) 8×8 Systolic Array (`pe.v`, `systolic_array.v`)**:
   - **Why OS**: Even at maximum kernel size $K = 16$ (256 MACs/output), every partial sum stays inside its PE's 24-bit accumulator ($\max \text{acc} = 16^2 \times 255^2 = \text{0xFE0100} < 2^{24}$), requiring **0 bytes** of partial-sum SRAM and **0** multi-pass accumulation logic outside the array.
   - **Self-timed 4-bit Director**: Because `acc[23:16] <= 8'hFE`, `8'hFF` unambiguously tags kernel packets on the shared 24-bit vertical bus. `kernel_gate` seeds columns `0..7` with `{1, 3, 5, 7, 1, 3, 5, 7}`; each PE increments its counter on every hop and drains automatically at `4'b1111`, eliminating global drain fanout.
2. **Word-Aligned Image SRAM & Zero-Arbiter Dual-Port Read (`image_sram.v`, `image_reader.v`)**:
   - Storing each row at a 16-word stride (`{row[4:0], word[3:0]}`) across two 2 KB macros (`4 KB` total) and streaming $L = \lceil (\text{sc} + K - 1)/4 \rceil \cdot 4$ pixels/row ensures lane $r$ requests a new word only when $(t - r) \bmod 4 = 0$. Therefore **Port A always serves rows `0..3`** and **Port B always serves rows `4..7`** with zero arbitration overhead.
3. **Stall-Free Passes + 2-Pass Overlap (`controller.v`)**:
   - Waiting for ping-pong output half `br % 2` (`br < freed + 2`) before starting a pass eliminates mid-pass stall routing across 64 PEs.
   - Starting the next pass once `since_end >= GAP_END (10)` (exact minimum verified by `tb_top_monitor` sweep: `9` fails with 48 errors, `10` passes with 0 errors) overlaps drain with compute, cutting `p6` cycles by **−8.3%** (**−23.2%** on $K=3$).
4. **Early Phase 3 & Bottom-Row Aggregation (`controller.v`, `image_reader.v`)**:
   - For $N > 32$, compute begins on Unit 0 as soon as `first_unit_done` pulses while `input_loader` fills Unit 1 concurrently (saving ~512 cycles per $N=64$ job).
   - When the bottom output row has height `last_sz <= 4`, full-width tiles (`bc < nb - 1`) are packed horizontally across all 8 PE rows (`map_lane`), collapsing up to 7 narrow-height passes into 1 (saving ~1,950+ cycles on `p6` $K=16$).
   - Combined cycle optimizations cut the reference workload (`p6`) from **25,775 → 20,247 cycles (−21.4%)**.
5. **Timing & Power Circuit Optimizations (`fast_arith.v`, `clk_gate.v`, `scaler.v`, `input_loader.v`)**:
   - **Critical path fixes**: 2-stage pipelined `scaler.v` + precomputed `job_bias` (breaks `23.1 ns` path); precomputed `input_loader.v` row constants (breaks `22.7 ns` path); 100% registered SRAM read interfaces in `kernel_feeder.v` and `output_streamer.v` (breaks `19.2 ns` path).
   - **Custom arithmetic**: Fused 9-row 4-stage Dadda CSA MAC + 24-bit Kogge-Stone adder (`dadda_mac_8x8_24`) in all 64 PEs (0 extra pipeline FFs) and `dadda_mul_24x8` + `kogge_stone_32` in all 4 scalers.
   - **Power**: Operand isolation on idle PE/scaler datapaths + depth-1 `sky130_fd_sc_hd__dlclkp_4` ICG clock gating across PEs, feeders, scalers, shifters, and all 4 SRAM macros.

---

## 2. On-Chip Memory & SRAM Macro Inventory

Total on-chip SRAM is **6 KB** (strictly within the **8 KB** limit); all bulk data (kernel, image, output buffer) lives in PDK SRAM macros with **zero flip-flop bulk buffers**:

| Instance | PDK Macro | Capacity | Organization | Role |
| :--- | :--- | :---: | :--- | :--- |
| `u_ksram.u_sram` | `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | `256 × 32` | Kernel weights (Bank 0 in Base; Banks 0 & 1 in Overlapped) |
| `u_isram.u_sram0` | `sky130_sram_2kbyte_1rw1r_32x512_8` | 2 KB | `512 × 32` | Image rows `0..31` (or ping-pong unit in Overlapped) |
| `u_isram.u_sram1` | `sky130_sram_2kbyte_1rw1r_32x512_8` | 2 KB | `512 × 32` | Image rows `32..63` (or ping-pong unit in Overlapped) |
| `u_osram.u_sram` | `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | `256 × 32` | Ping-pong output buffer (2 halves × 8 rows × 16 words) |
| **Total** | **4 PDK OpenRAM Macros** | **6 KB** | — | **≤ 8 KB spec limit** |

---

## 3. Flip-Flop Inventory by Block (Working Set Only)

> **Note**: Exact post-synthesis FF totals below reflect the current baseline signoff (`final/`, **4,992 FFs**) alongside the itemized architectural register map of the optimized Base RTL (**~5,366 FFs** before Phase 4 synthesis). Exact Yosys `stat.rpt` counts will be updated in Phase 4 immediately after LibreLane synthesis of both Base and Overlapped builds.

| Block / Module | Est. FFs (Base RTL) | What Each Block Stores (Working Set Only) |
| :--- | ---: | :--- |
| `systolic_array` (`64 × pe`) | **3,840** | Per PE (60 FFs): 24b `acc`, 24b `bus_out`, 8b `x_out`, 4b `director` |
| `row_feeder` (8 lanes) | **256** | 8 × 32-bit active pixel shift registers (1 word/row working set) |
| `kernel_feeder` + `8 × kernel_gate` | **347** | `kreg0` (32b), 1-word `kbuf` (32b), 2-cycle column skew pipes (`14 × 8b` + `14b` start), 8 × 14b gate counters, registered SRAM pins |
| `image_reader` | **136** | Single lane-0 `(i, q)` counter, pass config latches, delay lines (`act_d`, `pid_d`, `rdw_d`, `i_d`, `qw_d`), registered SRAM/load outputs |
| `input_loader` | **165** | FSM state, precomputed job constants, 24b 0..3-byte row-aligner carry, registered SRAM write outputs |
| `output_stage` (`mux_director` + `4× scaler` + `4× shifter`) | **309** | 5b `director_reg`, 4 × (32b `prod_r` + 33b `s1_scaled` + 8b `pixel` + 3b valid enables) |
| `output_streamer` | **204** | 4 × 33b output stream FIFO (4 words for backpressure/registered read), 24b carry repacker, registered SRAM read pins |
| `controller` (Base) | **106** | Job config (`job_K/M/s/bias`, `out_size`, `nb_m1`, `last_sz`), issue `(br, bc)` & write `(wbr, wbc, pv)` counters, `inflight`, `since_end`, `freed` |
| `image_sram` / `output_sram` wrappers | **3** | `rd0_unit_q`, `rd1_unit_q`, `rd_vld` (1-cycle read-select flags) |
| **Total (Base RTL)** | **~5,366** | *Overlapped adds ~71 FFs in `controller.v` (`pend_*`, `load_for_run`, `ir_reads_first`)* |

*(Baseline `final/` Yosys synthesis count: **4,992 FFs** = `4,377 dfrtp_2` + `516 dfstp_2` + `99 dfxtp_2`, `44,377` synthesized stdcells, `70,522` post-PnR stdcells.)*

---

## 4. Physical Implementation, Library Fix & Signoff Waivers

### 4.1 OpenRAM `.lib` Fix & Extrapolated-Slew Side Effect
- **Required Fix**: Per `docs/project.pdf` (Memory section), local copies of both OpenRAM `.lib` files are stored in [`config/lib/`](../config/lib/) with `max_transition` on `addr0`, `addr1`, and `wmask0` relaxed from `0.04 ns` to the OpenRAM PR #306 default of `0.5 ns` (avoiding OpenROAD error `RSZ-0090`). Both `config/config.json` and `config/config_overlapped.json` point to these local copies using relative `dir::lib/...` paths.
- **Side Effect**: The vendor `.lib` lookup tables only characterize input transitions up to `0.04 ns`; slower signal slews above `0.04 ns` are therefore linearly extrapolated by OpenSTA during static timing and power analysis.

### 4.2 Flow Checks & Waiver Justification
Every LibreLane 3.0.14 check is executed (Magic DRC, KLayout DRC, Netgen LVS, Antenna, GDS XOR), using LibreLane's unmodified default SDC (zero forbidden timing-constraint overrides):
- **Detailed Route DRC**: `0` errors (**PASS**).
- **KLayout DRC**: `0` errors (**PASS**).
- **Netgen LVS**: `0` errors — circuits match uniquely (**PASS**).
- **Antenna Check**: `0` violating nets / `0` violating pins (**PASS**).
- **GDS XOR**: `0` differences (**PASS**).
- **Magic DRC Waiver (`"MAGIC_DRC_USE_GDS": false`)**: When Magic flattens the vendor OpenRAM macro GDS directly, it flags internal PDK SRAM bitcell geometry (`16,405,983` internal bitcell flags in the baseline run) that originates strictly inside the unmodified PDK macro GDS. Setting `"MAGIC_DRC_USE_GDS": false` checks the top-level routing against the OpenRAM LEF abstracts while **KLayout DRC** verifies full-GDS signoff with **0 errors**.
- **Max Slew / Max Cap Warnings**: Baseline run reported `18,729` max-slew and `120` max-cap warnings (largely attributable to the OpenRAM pin slew limits and high-fanout nets). Depth-1 ICG gating and registered SRAM interfaces in the Phase 4 run are expected to substantially reduce these; exact post-PnR counts will be recorded in Section 5 after Phase 4.

---

## 5. PPA Evaluation & Overlapped Bonus Comparison

All grading metrics follow `docs/project.pdf` (p. 30–31), evaluated at the typical corner (`nom_tt_025C_1v80`) on the reference workload **`p6` (`N=64, K=3` + `N=64, K=16`)**:
- **Effective Clock Period**: $T_{\text{eff}} = \text{CLOCK\_PERIOD} - \text{timing\_\_setup\_\_ws\_\_corner:nom\_tt\_025C\_1v80}$
- **PPA Area**: `design__instance__area__stdcell + design__instance__area__macros` *(die area excluded)*
- **Time**: $\text{cycles}_{p6} \times T_{\text{eff}}$ &nbsp;|&nbsp; **Energy**: $\text{power\_\_total} \times \text{Time}$

| Metric | Baseline Signoff (`final/` Dec 9) | Current Base (RTL / Pending Phase 4 PnR) | Current Overlapped (`+define+OVERLAPPED`, Phase 4) |
| :--- | ---: | ---: | ---: |
| **Effective Clock ($T_{\text{eff}}$, typical)** | `14.316 ns` (`69.85 MHz`) | *Pending Phase 4 (`final/metrics.json`)* | *Pending Phase 4 (`final_overlapped/metrics.json`)* |
| **PPA Area (stdcell + macros)** | `1.5705 mm²` (`0.6200 + 0.9505`) | *Pending Phase 4* | *Pending Phase 4* |
| **Total Power (`power__total`)** | `30.81 mW` | *Pending Phase 4* | *Pending Phase 4* |
| **Ref Workload (`p6`) Cycles** | `25,775` (`5,223 + 20,552`) | **`20,247`** (`3,264 + 16,983`, **−21.4%**) | **Batch overlap active** *(exact batch total recorded in Phase 4)* |
| **Ref Workload (`p6`) Time** | `0.3690 ms` | *Pending Phase 4* | *Pending Phase 4* |
| **Ref Workload (`p6`) Energy** | `11.367 µJ` | *Pending Phase 4* | *Pending Phase 4* |
| **Verification (RTL / GLS)** | 76/76 RTL · 9/9 GLS | **11/11 unit · 9/9 public + stress RTL (0 mon err)** | **9/9 public + stress RTL (0 mon err)** |

---

## 6. Team Contributions

- **Core Array, Arithmetic & Cycle Simulator**: `pe.v`, `systolic_array.v`, `fast_arith.v`, `clk_gate.v`, cycle-accurate simulator.
- **Subteam 1 (Input Stream → Systolic Array)**: `input_loader.v`, `kernel_sram.v`, `image_sram.v`, `image_reader.v`, `row_feeder.v`, `kernel_gate.v`, `kernel_feeder.v`, plus unit & integration testbenches (`tb_input_loader`, `tb_input_srams`, `tb_image_reader`, `tb_feeders`, `tb_input_to_array`).
- **Subteam 2 (Systolic Array → Output Stream)**: `mux_director.v`, `scaler.v`, `shifter.v`, `output_stage.v`, `output_sram.v`, `output_streamer.v`, plus unit testbenches (`tb_scaler`, `tb_output_stage`, `tb_output_sram`, `tb_output_streamer`).
- **Integration, Controller, Physical Flow & Verification**: `controller.v` (Base + `OVERLAPPED`), `conv_accel.v`, `tb_top_monitor.v`, `scripts/test_and_report.py`, `Makefile`, `config/config*.json`, LibreLane 3.0.14 PnR/signoff, GLS, and documentation suite.
