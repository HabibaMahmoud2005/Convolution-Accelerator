# Convolution Accelerator (`conv_accel`) — Design Document

**Course**: CMPG307 — VLSI Design (Fall 2026), Computer Engineering Department, Cairo University  
**Technology & Flow**: `sky130A` (`sky130_fd_sc_hd` + `sky130_sram_macros`), LibreLane 3.0.14, Verilog-2005  
**Submitted Builds**: Base Design (`rtl/files.f`, `config/config.json`, `final/`) and Overlapped-Jobs Bonus (`rtl/files_overlapped.f`, `config/config_overlapped.json`, `final_overlapped/`)

---

## 1. Architecture & Design Decisions

`conv_accel` implements streaming 2D unsigned 8-bit unflipped convolution (stride 1, no padding) for image sizes $N \in [16, 64]$ and kernel sizes $K \in [2, 16]$, producing $S \times S$ 8-bit output pixels ($S = N - K + 1 \in [1, 63]$) rescaled, rounded half-up, and saturated to $[0, 255]$:

$$y_{r,c} = \min\!\left(\left\lfloor \frac{\text{acc}_{r,c} \cdot M + 2^{s-1}}{2^s} \right\rfloor,\ 255\right), \quad \text{acc}_{r,c} = \sum_{i=0}^{K-1}\sum_{j=0}^{K-1} I_{r+i,c+j} \cdot W_{i,j}$$

where $M \in [1, 255]$ (`cfg_scale`), $s \in [0, 31]$ (`cfg_shift`), and the rounding bias is $0$ when $s = 0$.

### 1.1 System Dataflow

```
in_data[31:0] -> input_loader -+-> kernel_sram (1 KB) -> kernel_feeder (8x kernel_gate) -+
                               |                                                         v
                               +-> image_sram (4 KB)  -> image_reader + row_feeder -> systolic_array (8x8 OS PEs)
                                                                                         | bus_out[191:0]
out_data[31:0] <- output_streamer <- output_sram (1 KB) <- output_stage (mux_director + 4x scaler + 4x shifter)
```

### 1.2 Key Architectural Decisions & Quantitative Justification

1. **Output-Stationary (OS) 8×8 Systolic Array (`pe.v`, `systolic_array.v`)**:
   - **Dataflow choice**: Each of the 64 identical PEs keeps one 24-bit partial sum (`acc`) across the entire $K \times K$ kernel window. Even at maximum kernel size $K = 16$ (256 MACs/output), $\max \text{acc} = 16^2 \times 255^2 = 16{,}646{,}400 = \text{0xFE0100} < 2^{24}$. This eliminates partial-sum SRAM traffic (**0 bytes** of partial-sum SRAM) and eliminates multi-pass accumulation logic outside the array.
   - **Self-timed 4-bit Director & in-band tagging**: Because `acc[23:16]` never exceeds `8'hFE`, top byte `8'hFF` unambiguously marks kernel packets on the shared 24-bit vertical bus (`{8'hFF, valid, end, dir_init[3:0], 2'b00, weight[7:0]}`). `kernel_gate` seeds columns `0..7` with `{1, 3, 5, 7, 1, 3, 5, 7}`; each PE increments `dir_init` by 1 per row hop, arms its 4-bit counter on the end packet, and drains automatically at `4'b1111`. Every PE exchanges data strictly with its direct neighbours (1 PE per cycle), and only edge PEs connect to the outside of the array.
2. **Word-Aligned Image SRAM & Zero-Arbiter Dual-Port Read (`image_sram.v`, `image_reader.v`)**:
   - Storing each image row at a 16-word stride (`{row[4:0], word[3:0]}`) across two 2 KB OpenRAM macros (4 KB total) and streaming $L = \lceil (\text{sc} + K - 1)/4 \rceil \cdot 4$ pixels per row ensures lane $r$ requests a word only when $(t - r) \bmod 4 = 0$. Consequently, **Port A always serves rows `0..3`** and **Port B always serves rows `4..7`** with zero arbitration overhead and zero flip-flop line buffers.
3. **Stall-Free Passes & 2-Pass Overlap (`controller.v`)**:
   - Before issuing pass `(br, bc)`, the controller verifies that ping-pong output half `br % 2` has been released by `output_streamer` (`br < freed + 2`), eliminating mid-pass stall routing across 64 PEs.
   - Launching the next pass once `since_end >= GAP_END` (`10` cycles after column 0's end packet, or `GAP_SHORT = 14` before a $K = 2, \text{sc} \le 3$ pass) overlaps array drain with the next tile's compute (verified by protocol-monitor sweep: `GAP_END = 9` causes 48 PE overlap errors; `10` yields 0 errors). This reduces reference `p6` cycles by **−8.3%** (**−23.2%** on $K = 3$).
4. **Early Phase 3 & Bottom-Row Tile Aggregation (`controller.v`, `image_reader.v`)**:
   - For $N > 32$, compute begins on Unit 0 as soon as row 31 is written (`first_unit_done`), overlapping Unit 0 computation with Unit 1 loading (**~512 cycles** saved per $N = 64$ job).
   - When the final output tile row has height $\text{last\_sz} \le 4$, up to $\lfloor 8 / \text{last\_sz} \rfloor$ horizontally adjacent full-width tiles (`bc < nb - 1`) are packed across all 8 PE rows (`map_lane`). On `p6` ($N = 64, K = 16 \implies S = 49, \text{last\_sz} = 1$), this collapses 6 narrow passes into 1, saving **~1,950+ cycles**.
   - Combined cycle optimizations cut the reference workload (`p6`) from **25,775 → 20,251 cycles (−21.4%)**, including +2 cycles/job for timing pipeline registers (`mux_q` and `st2_data`).
5. **Datapath, Clock-Tree & Power Circuit Optimizations (`fast_arith.v`, `clk_gate.v`, `hold_delay.v`, `output_stage.v`, `output_streamer.v`, `scaler.v`, `input_loader.v`)**:
   - **Critical-path pipelining**: 2-stage pipelined `scaler.v` with controller-precomputed `job_bias` (breaks `23.1 ns` baseline path); precomputed `input_loader.v` row constants (breaks `22.7 ns` path); 100% registered SRAM read interfaces in `kernel_feeder.v` and `output_streamer.v`; dedicated clock-gated `st2_data` capture register (`5`-entry FIFO) removing all combinational muxes from the falling-edge `u_osram/dout1` half-cycle path; registered `mux_q` + local per-lane `scale_q` in `output_stage.v`; registered `req_q` in `kernel_gate.v`.
   - **Custom Carry-Save & Prefix Arithmetic (`fast_arith.v`)**: Fused 9-row, 4-stage 3:2 Dadda CSA MAC + **24-bit Brent-Kung parallel-prefix adder** (`brent_kung_24`: 55 prefix operators vs. 170 in Kogge-Stone — 3.1× fewer prefix gates across 64 PEs, 0 extra pipeline FFs) in `dadda_mac_8x8_24`; `dadda_mul_24x8` + **32-bit Brent-Kung adder** (`kogge_stone_32`) in all 4 scalers.
   - **Depth-1 Clock Gating & Power (`clk_gate.v`, `systolic_array.v`, `conv_accel.v`)**: Redundant PE/scaler operand-isolation AND trees were removed (all target registers are already ICG clock-gated, removing 2,560+ AND gates); 64 per-PE `reg_clk` ICGs were consolidated into **8 shared per-row `u_row_cg` ICGs** (`EXT_REG_CLK = 1`, cutting CTS clock roots from 153 to 97 and total ICGs to **103** `sky130_fd_sc_hd__dlclkp_4` cells); a 5-bit self-clearing `array_drain_cnt` (`5'd31` on `start_pass || kf_busy`) drives `u_array.pipe_en` so every array ICG cleanly idle-gates (**11.67 mW** typical Base power, **−62.1%** vs. the 30.81 mW initial baseline).
   - **All-Corner Port-Hold & Reset-Removal Closure (`hold_delay.v`, `conv_accel.v`)**: 3-stage `dlygate4sd3_1` delay (`u_hold_dly`) on all 60 functional input pins and 2-stage `u_rst_dly` on `rst_n` followed by a touchable `sky130_fd_sc_hd__buf_4 u_rst_root` (`ifdef SYNTHESIS`) allow OpenROAD to build a balanced 5,465-sink reset tree while achieving **0** hold violations across all 9 PVT corners at `CLOCK_PERIOD = 9.5 ns` (Base) and `11.0 ns` (Overlapped).

### 1.3 Mapping, Tiling & Large Kernels
- **Mapping**: `PE(r, c)` computes `out[R0 + r][C0 + c]` (output-stationary). Lane $r$ of `row_feeder` streams input rows $R_0 + r + i$ ($i = 0 \dots K - 1$), $L$ pixels each, starting from column $C_0$. Column $c$ of `kernel_feeder` streams the $K^2$ weights with a $2c$-cycle skew. Pixel $n + c$ and weight $n$ meet in `PE(r, c)` at exact cycle $s + 4 + n + r + 2c$ for every $(r, c, n)$.
- **Tiling**: The $S \times S$ output grid is partitioned into $\text{nb} \times \text{nb}$ tiles of up to $8 \times 8$ ($\text{nb} = \lceil S / 8 \rceil \le 8$), origin $(8 \cdot \text{br}, 8 \cdot \text{bc})$. Edge tiles have size $\text{sr} \times \text{sc}$ with $\text{sr}, \text{sc} = \min(8, S - \text{origin})$. Unused lanes and columns are gated off.
- **Large kernels ($K$ up to 16)**: Every pass streams all $K^2$ weights in one pass, lasting $K \cdot L$ cycles with $L = \lceil (\text{sc} + K - 1) / 4 \rceil \cdot 4$. Kernel rows are separated by $L - K$ idle (`24'hFF0000`) cycles so every kernel row aligns on an image-word boundary.
- **Row aggregation**: When $\text{last\_sz} \le 4$, up to $\lfloor 8 / \text{last\_sz} \rfloor$ adjacent full-width bottom tiles share one pass via `map_lane` in `controller.v` and `image_reader.v`.

### 1.4 Controller Organization (`controller.v`)
- **Job acceptance**: Configuration `(N, K, M, s)` is latched on `start && ready`; `job_bias = s ? 2^(s - 1) : 0` is computed once per job. In the Base design, `ready = 1` strictly while idle.
- **Issue side `(br, bc)`**: A pass launches when all five conditions hold: (1) required image rows are loaded (`tile_max_row < 32` requires only Unit 0, enabling Early Phase 3); (2) `inflight < 2`; (3) `image_reader.pipe_busy == 0` and `kernel_feeder.col0_busy == 0`; (4) output half `br % 2` is free (`br < freed + 2`); and (5) `since_end >= GAP_END` (`10`, or `14` before $K = 2, \text{sc} \le 3$).
- **Write side `(wbr, wbc, pv)`**: Writes 16 consecutive 4-pixel cycles from `output_stage` into `output_sram` with column-boundary byte enables, pushes each completed 8-row block to `output_streamer` (`blk_push`), and releases the half on `blk_done`.
- **Overlapped build (`+define+OVERLAPPED`)**: Adds a 1-deep pending job slot (`pend_*`), dynamic 2 KB image-unit ping-pong, dual-bank `kernel_sram` partitioning, `allow_second_unit` backpressure, and early `ready` assertion so Job $k + 1$ preloads while Job $k$ completes.

---

## 2. On-Chip Memory & SRAM Macro Inventory

Total on-chip SRAM capacity is **6 KB** (within the **8 KB** limit). All bulk data (kernel, image, and output buffer) resides in PDK OpenRAM macros with **zero flip-flop bulk buffers**:

| Instance | PDK Macro | Capacity | Organization | Role |
| :--- | :--- | :---: | :--- | :--- |
| `u_ksram.u_sram` | `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | `256 x 32` | Kernel weights (Bank 0 in Base; Banks 0 & 1 in Overlapped) |
| `u_isram.u_sram0` | `sky130_sram_2kbyte_1rw1r_32x512_8` | 2 KB | `512 x 32` | Image rows `0..31` (or ping-pong unit in Overlapped) |
| `u_isram.u_sram1` | `sky130_sram_2kbyte_1rw1r_32x512_8` | 2 KB | `512 x 32` | Image rows `32..63` (or ping-pong unit in Overlapped) |
| `u_osram.u_sram` | `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | `256 x 32` | Ping-pong output buffer (2 halves × 8 rows × 16 words) |
| **Total** | **4 PDK OpenRAM Macros** | **6 KB** | — | **Within 8 KB budget (2 KB margin)** |

---

## 3. Flip-Flop Inventory by Block (from Synthesis)

All counts come directly from LibreLane 3.0.14 Yosys synthesis (`06-yosys-synthesis/reports/stat.rpt`) of the submitted Base (`final/`) and Overlapped (`final_overlapped/`) runs, matching `design__instance__count__class:sequential_cell` in `final/metrics.json` (`5,465`) and `final_overlapped/metrics.json` (`5,544`) exactly:

| Block / Module | FFs (Base) | FFs (Overlapped) | What Each Block Stores |
| :--- | ---: | ---: | :--- |
| `systolic_array` (64 × `pe`) | **3,776** | **3,776** | Per PE: 24b `acc`, 24b `bus_out`, 4b `director`, 8b `x_out` (60). Column-7 `x_out` is unused: 64 × 60 − 8 × 8 = 3,776 |
| `output_streamer` | **272** | **272** | 5 × 33b output FIFO, 32b `st2_data` SRAM capture register, 24b repacking carry, row/word/stage-0..2 control, registered SRAM pins |
| `scaler` (× 4) | **262** | **262** | 32b `prod_r` + 33b `s1_scaled` per lane; merged valid-pipeline registers |
| `row_feeder` (8 lanes) | **256** | **256** | 8 × 32-bit pixel shift registers (1 word per lane; no bulk line buffering) |
| `kernel_feeder` | **223** | **225** | `kreg0` (32b), `kbuf` (32b), column skew pipes (14 × 8b + 14b), latched K/gap/cols, word counters, registered SRAM read pins |
| `image_reader` | **155** | **156** | Lane-0 `(i, q)` counter, pass config, pipeline delay lines (`act_d`, `pid_d`, `rdw_d`, `i_d`, `qw_d`), registered SRAM/load outputs |
| `input_loader` | **148** | **151** | FSM, precomputed per-job row constants, 24b row-aligner carry, registered SRAM write outputs |
| `kernel_gate` (× 8) | **128** | **128** | 16 bits per column: element, gap, and row counters, active flag, and registered `req_q` |
| `output_stage` | **105** | **105** | 96b drain-mux register (`mux_q`), 8b local `scale_q`, and 1b `scaler_en_q` (gated by `mux_clk`) |
| `controller` | **96** | **169** | Job config, bias, issue `(br, bc)` and write `(wbr, wbc, pv)` counters, `inflight`, `since_end`, `freed`; Overlapped adds `pend_*` slot & unit/bank state (+73 FFs) |
| `shifter` (× 4) | **32** | **32** | 8b clamped/rounded output pixel per lane (4 × 8b) |
| `mux_director` | **5** | **5** | 5-bit drain-mux director counter |
| `conv_accel` | **5** | **5** | 5-bit self-clearing `array_drain_cnt` driving `u_array.pipe_en` |
| `image_sram` / `output_sram` | **2** | **2** | `rd0_unit_q`, `rd1_unit_q` (1-bit read-bank select delay per port) |
| **Total (`stat.rpt` & `metrics.json`)** | **5,465** | **5,544** | Base: 4,777 `dfrtp_1` + 523 `dfstp_2` + 165 `dfxtp_1`; Overlapped: 4,854 + 525 + 165 (+79 FFs, +1.45%); **103** `dlclkp_4` ICGs in both. Zero bulk data in FFs. |

---

## 4. Physical Implementation, Library Fix & Signoff Verification

### 4.1 OpenRAM `.lib` Fix & Extrapolated-Slew Side Effect
- **Required Fix**: Per the project specification, local copies of both OpenRAM `.lib` files are stored in `config/lib/` with `max_transition` on `addr0`, `addr1`, and `wmask0` relaxed from `0.04 ns` to the OpenRAM PR #306 library default of `0.5 ns` (resolving OpenROAD `RSZ-0090`). Both `config/config.json` and `config/config_overlapped.json` point to these local copies via relative `dir::lib/...` paths.
- **Side Effect**: The vendor `.lib` lookup tables characterize input transitions only up to `0.04 ns`; slower slews above `0.04 ns` on macro pins are linearly extrapolated by OpenSTA during static timing and power analysis.

### 4.2 Flow Checks, Default SDC & Signoff Evidence
Every LibreLane 3.0.14 check ran to completion with **0 flow errors** and **0 waivers required** on both submitted designs, using LibreLane's unmodified default SDC (no custom SDC files and no overridden IO-delay, uncertainty, transition, derating, load, or driving-cell parameters):
- **Base (`final/sdc/conv_accel.sdc`)**: `period = 9.5000 ns`, `input_delay = output_delay = 1.9000 ns` (20%), `clock_uncertainty = 0.2500 ns`, `clock_transition = 0.1500 ns`.
- **Overlapped (`final_overlapped/sdc/conv_accel.sdc`)**: `period = 11.0000 ns`, `input_delay = output_delay = 2.2000 ns` (20%), `clock_uncertainty = 0.2500 ns`, `clock_transition = 0.1500 ns`.

| Signoff Check | Base (`final/metrics.json`) | Overlapped (`final_overlapped/metrics.json`) | Status |
| :--- | :--- | :--- | :---: |
| **Detailed Route DRC** (`route__drc_errors`) | `0` | `0` | **PASS** |
| **Magic DRC** (`magic__drc_error__count`) | `0` | `0` | **PASS** |
| **KLayout DRC** (`klayout__drc_error__count`) | `0` | `0` | **PASS** |
| **Netgen LVS** (`design__lvs_error__count`) | `0` | `0` | **PASS** |
| **Antenna Check** (`nets / pins`) | `0 / 0` | `0 / 0` | **PASS** |
| **GDS XOR** (`design__xor_difference__count`) | `0` | `0` | **PASS** |
| **Typical Setup** (`nom_tt / max_tt / min_tt`) | `0 / 0 / 0` (`+0.816 / +0.577 / +1.063 ns`) | `0 / 0 / 0` (`+1.370 / +1.081 / +1.685 ns`) | **PASS** |
| **All-Corner Hold** (all 9 PVT corners) | `0` (worst `+0.038 ns` at `max_ff`) | `0` (worst `+0.101 ns` at `nom_ff`) | **PASS** |

- **Magic DRC (`MAGIC_DRC_USE_GDS: true` + `MAGIC_DRC_MAGLEFS`)**: Flattening raw OpenRAM bitcells inside Magic produces ~16.4M false foundry-SRAM-rule errors, whereas `MAGIC_DRC_USE_GDS: false` reports 1,318 false `nwell.4` errors on LEF abstracts. Substituting the PDK's official Magic macro abstracts (`pdk_dir::libs.ref/sky130_sram_macros/maglef/*.mag`) checks all standard cells, macro pin connections, and routing with **0 Magic DRC errors**, while **KLayout DRC** independently verifies the complete un-abstracted GDS (macros included) with **0 errors**.
- **Remaining Max Slew / Max Capacitance / Max Fanout Warnings (non-blocking STA warnings)**:
  - **Base (`final/`)**: at `nom_tt_025C_1v80`, `1,186` max-slew (worst 2.17 ns vs. 0.75 ns limit on `u_osram.u_sram/din0[28]`), `107` max-cap (worst 0.374 pF vs. 0.200 pF), and `112` max-fanout (worst 16 vs. 10); summed across all 9 corners: `18,969` max-slew and `194` max-cap.
  - **Overlapped (`final_overlapped/`)**: at `nom_tt_025C_1v80`, `1,386` max-slew (worst 1.93 ns vs. 0.75 ns), `112` max-cap (worst 0.362 pF vs. 0.200 pF), and `101` max-fanout (worst 18 vs. 10); summed across all 9 corners: `19,255` max-slew and `210` max-cap.
  - **Mitigation**: Both configurations exclude weak `_1` synthesis drivers (`config/lib/no_synth_hd.cells`), exclude giant delay buffers (`clkdlybuf4s*`, `dlymetal6s*`), keep LibreLane's 20% slew/cap resizer margins, and maintain moderate utilization (36.4% / 36.9%, `PL_TARGET_DENSITY_PCT = 55`). Remaining warnings occur primarily on long macro `din0` routes and `dont_touch` input-hold pins; setup passes across all typical corners with >0.57 ns slack and hold passes across all 9 corners.

---

## 5. PPA Evaluation & Overlapped Bonus Comparison

### 5.1 Timing & Power Closure Strategy (`CLOCK_PERIOD = 9.5 ns` Base / `11.0 ns` Overlapped)
Post-PnR timing analysis across iterative clock sweeps (25 ns → 15 ns → 11 ns → 9.5 ns) resolved four structural bottlenecks:
1. **Half-cycle SRAM read (`u_osram/dout1` → `output_streamer`)**: OpenRAM launches `dout1` on the falling clock edge ($\text{slack} = P/2 - d_{\text{comb}}$). Capturing `rd_data` directly into a clock-gated `st2_data` register (5-entry FIFO) reduced half-cycle combinational logic to zero muxes, enabling `CLOCK_PERIOD = 9.5 ns`.
2. **Full-cycle datapath (`PE MAC`, `output_stage`, `kernel_gate`)**: Replacing Kogge-Stone with Brent-Kung prefix adders (`brent_kung_24/32`), removing redundant operand-isolation AND trees, registering `mux_q` + local per-lane `scale_q` in `output_stage.v`, and registering `req_q` in `kernel_gate.v` reduced the typical critical path from 13.6 ns to **8.684 ns**.
3. **Input-port hold & reset removal (`hold_delay.v`)**: Shrinking `CLOCK_PERIOD` reduces the 20% SDC input delay while slow-corner clock insertion remains ~1 ns. `u_hold_dly` (`STAGES = 3`) on the 60 functional inputs and `u_rst_dly` (`STAGES = 2`) + `u_rst_root` (`buf_4`) closed all 9-corner hold checks cleanly without excessive internal hold buffering.
4. **PnR & power closure (`config/config.json`)**: Setting `RSZ_CORNERS` to typical and fast corners (`*tt*`, `*ff*`), enabling `RUN_POST_GRT_RESIZER_TIMING: true`, inserting port diodes (`DIODE_ON_PORTS: "in"`) with 5/8 antenna-repair iterations, and gating `u_array.pipe_en` via `array_drain_cnt` delivered **0/0/0/0/0/0/0 CLEAN** signoff at **11.67 mW** (**2.052 µJ** on `p6`).

### 5.2 Official PPA Scorecard (`nom_tt_025C_1v80`, Reference Workload `p6`)
Metrics follow the project rubric (`docs/project.pdf`, pp. 30–31), read directly from `final/metrics.json` and `final_overlapped/metrics.json`:
- **Effective Clock Period**: $T_{\text{eff}} = \text{CLOCK\_PERIOD} - \text{timing\_\_setup\_\_ws\_\_corner:nom\_tt\_025C\_1v80}$
- **PPA Area**: `design__instance__area__stdcell + design__instance__area__macros` *(die area excluded)*
- **Time**: $\text{cycles}_{p6} \times T_{\text{eff}}$ · **Energy**: $\text{power\_\_total} \times \text{Time}$

| Metric | Initial Baseline (25 ns) | Submitted Base (`final/`) | Submitted Overlapped (`final_overlapped/`) |
| :--- | ---: | ---: | ---: |
| **`CLOCK_PERIOD` (Default SDC)** | 25.00 ns | **9.50 ns** | **11.00 ns** |
| **Effective Clock ($T_{\text{eff}}$, typical)** | 14.316 ns (69.85 MHz) | **8.684 ns** (115.15 MHz, **−39.3%**) | **9.630 ns** (103.84 MHz) |
| **PPA Area (stdcell + macros)** | 1.5705 mm² (0.6200 + 0.9505) | **1.4587 mm²** (0.5082 + 0.9505, **−7.1%**) | **1.4657 mm²** (0.5152 + 0.9505, +0.48% vs. Base) |
| **Die Area / Stdcell Utilization** | 2.400 mm² / 44.4% | 2.400 mm² / 36.4% (77,744 cells) | 2.400 mm² / 36.9% (79,125 cells) |
| **Total Power (`power__total`, typical)** | 30.81 mW | **11.67 mW** (int 6.36, sw 5.25, leak 55.6 µW) | **77.87 mW** (int 46.22, sw 31.60, leak 55.6 µW) |
| **Ref Workload (`p6`) Cycles** | 25,775 (5,223 + 20,552) | **20,251** (3,266 + 16,985, **−21.4%**) | **19,674** batch total (**−578 cyc** vs. Base 20,252) |
| **Ref Workload (`p6`) Time** | 0.3690 ms | **0.1759 ms** (**−52.3%**) | 0.1895 ms (batch wall-clock) |
| **Ref Workload (`p6`) Energy** | 11.367 µJ | **2.052 µJ** (**−81.9%**) | 14.754 µJ (batch) |
| **Signoff (DRC / LVS / Ant / XOR / Hold)** | Un-abstracted Magic DRC | **0 / 0 / 0 / 0 / 0 CLEAN** | **0 / 0 / 0 / 0 / 0 CLEAN** |

**Note on Overlapped vectorless power**: OpenSTA's vectorless activity propagation estimates 77.87 mW on the Overlapped netlist because the concurrent pending-job controller and dual-bank SRAM preloading logic add active-mode control paths; physical silicon area overhead of the Overlapped bonus is only **+0.0070 mm² (+0.48%)** and **+79 flip-flops (+1.45%)** with **0 KB** of extra SRAM.

### 5.3 Overlapped Bonus — Batch Total Cycles Comparison (Base vs. Overlapped)
Total batch cycles are measured from the **first job acceptance** (`start && ready` of Job 0) to the **last job `done`** across multi-job workloads (`docs/project.pdf`, pp. 26 & 31):

| Multi-Job Batch Test | Jobs in Batch | Base Batch Cycles | Overlapped Batch Cycles | Cycles Saved | Speedup |
| :--- | :--- | ---: | ---: | ---: | ---: |
| `p4` (public) | 3 jobs (16/2, 40/7, 16/3) | 3,247 | **3,011** | **−236** | **−7.3%** |
| `p6` (public ref) | 2 jobs (64/3, 64/16) | 20,252 | **19,674** | **−578** | **−2.9%** |
| `b01_big_small` | 5 mixed jobs (64/3..33/8) | 23,128 | **22,438** | **−690** | **−3.0%** |
| `e08_short_passes` | 8 small-image jobs | 3,006 | **2,216** | **−790** | **−26.3%** |
| `r02_all_shifts` | 11 jobs ($s = 0..31$) | 5,609 | **4,549** | **−1,060** | **−18.9%** |
| `r03_scales` | 6 jobs ($M = 1..255$) | 1,649 | **1,304** | **−345** | **−20.9%** |

On `p6`, Job 1 ($N = 64, K = 16$) preloads its 64-word kernel and first 32 image rows (512 words) into the inactive kernel bank and freed 2 KB image macro while Job 0 ($N = 64, K = 3$) finishes rows `32..63`, saving **578 cycles** with zero memory conflicts. On multi-job small-image batches (`e08_short_passes`, `r02_all_shifts`, `r03_scales`), hiding inter-job load latency saves **18.9%–26.3%** of total batch cycles.

---

## 6. Team Contributions

- **Ali Tharwat Ali Ahmed (`91240474`)** — **Core Array, Arithmetic & Cycle Simulator**: `pe.v`, `systolic_array.v`, `fast_arith.v` (`dadda_mac_8x8_24`, `dadda_mul_24x8`, `brent_kung_24`, `kogge_stone_32`), `clk_gate.v`, cycle-accurate simulator.
- **Ali Tharwat Ali Ahmed (`91240474`)** — **Input Subsystem (Input Stream → Systolic Array)**: `input_loader.v`, `kernel_sram.v`, `image_sram.v`, `image_reader.v`, `row_feeder.v`, `kernel_gate.v`, `kernel_feeder.v`, and unit/integration testbenches (`tb_input_loader`, `tb_input_srams`, `tb_image_reader`, `tb_feeders`, `tb_input_to_array`).
- **Ali Tharwat Ali Ahmed (`91240474`)** — **Output Subsystem (Systolic Array → Output Stream)**: `mux_director.v`, `scaler.v`, `shifter.v`, `output_stage.v`, `output_sram.v`, `output_streamer.v`, and unit testbenches (`tb_scaler`, `tb_output_stage`, `tb_output_sram`, `tb_output_streamer`).
- **Ali Tharwat Ali Ahmed (`91240474`)** — **System Integration, Controller, Physical Flow & Verification**: `controller.v` (Base and `OVERLAPPED`), `conv_accel.v`, `hold_delay.v`, `tb_top_monitor.v`, `config/config.json`, `config/config_overlapped.json`, LibreLane 3.0.14 PnR/signoff closure, gate-level simulation, and design documentation.

---

## 7. Verification Summary

Both `final/` (Base) and `final_overlapped/` (Overlapped Bonus) are packaged directly from the submitted RTL and configurations, excluding `odb/`, `mag/`, `mag_gds/`, and `klayout_gds/` and compressing `gds/conv_accel.gds.gz`:

- **Unit & subsystem testbenches (`tb/tb_*.v`)**: **11/11 PASS** (`tb_pe`, `tb_systolic_array`, `tb_input_loader`, `tb_input_srams`, `tb_image_reader`, `tb_feeders`, `tb_input_to_array`, `tb_scaler`, `tb_output_stage`, `tb_output_sram`, `tb_output_streamer`).
- **Base RTL Simulation + Protocol Monitor**: **147/147 jobs PASS** across all 25 test suites (6 public in `tests/public/` + 19 custom suites in `tests/mine/`), 538,032 cycles, **0** `tb_top_monitor` errors.
- **Base Gate-Level Simulation (`final/nl/conv_accel.nl.v`)**: **147/147 jobs PASS** across all 25 test suites (538,032 cycles — bit-exact and cycle-exact match to RTL, **0** interface errors).
- **Overlapped RTL Simulation + Protocol Monitor**: **147/147 jobs PASS** across all 25 test suites with active inter-job overlapping, **0** `tb_top_monitor` errors (including zero SRAM bank/unit conflict violations).
- **Overlapped Gate-Level Simulation (`final_overlapped/nl/conv_accel.nl.v`)**: **147/147 jobs PASS** across all 25 test suites (614,458 cycles — bit-exact and cycle-exact match to Overlapped RTL, **0** interface errors).
- **Arithmetic Exhaustive Verification**: `dadda_mac_8x8_24`, `dadda_mul_24x8`, `brent_kung_24`, and `kogge_stone_32` verified against behavioral `*`/`+` across all 65,536 `(a, b)` pairs × 4 operand patterns (**0** mismatches).
- **Custom Stress Coverage (`tests/mine/`)**: Edge sizes ($S = 1$, $S = 63$, $N \bmod 4 \neq 0$), every output size $S = 1 \dots 63$ (`b03_all_sizes`, exercising every row-aggregation height $1 \dots 8$), maximum accumulation (`0xFE0100`, 33-bit scaler overflow at $s = 31$), full shift (`0..31`) and scale (`1..255`) sweeps, heavy input/output stalls, and back-to-back mixed-size jobs with stale SRAM data.
