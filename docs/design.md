# Convolution Accelerator (`conv_accel`) — Design Document

**Course**: CMPG307 — VLSI Design (Fall 2026)  
**Target PDK & Flow**: `sky130A` (`sky130_fd_sc_hd` + `sky130_sram_macros`), LibreLane 3.0.14, Verilog-2005  
**Submitted Runs**: Base [`final/`](../final/) (`ppa_v3_champ_final`) · Overlapped Bonus [`final_overlapped/`](../final_overlapped/) (`ppa_v3_ovl_safe_final`)  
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
   - **Self-timed 4-bit Director**: Because `acc[23:16] <= 8'hFE`, `8'hFF` unambiguously tags kernel packets on the shared 24-bit vertical bus. `kernel_gate` seeds columns `0..7` with `{1, 3, 5, 7, 1, 3, 5, 7}`; each PE increments its counter on every hop and drains automatically at `4'b1111`, eliminating global drain fanout. Every PE communicates strictly with its direct neighbours (1 hop/cycle); only edge PEs connect to the outside of the array.
2. **Word-Aligned Image SRAM & Zero-Arbiter Dual-Port Read (`image_sram.v`, `image_reader.v`)**:
   - Storing each row at a 16-word stride (`{row[4:0], word[3:0]}`) across two 2 KB macros (`4 KB` total) and streaming $L = \lceil (\text{sc} + K - 1)/4 \rceil \cdot 4$ pixels/row ensures lane $r$ requests a new word only when $(t - r) \bmod 4 = 0$. Therefore **Port A always serves rows `0..3`** and **Port B always serves rows `4..7`** with zero arbitration overhead and zero flip-flop line buffers.
3. **Stall-Free Passes + 2-Pass Overlap (`controller.v`)**:
   - Waiting for ping-pong output half `br % 2` (`br < freed + 2`) before starting a pass eliminates mid-pass stall routing across 64 PEs.
   - Starting the next pass once `since_end >= GAP_END (10)` (exact minimum verified by `tb_top_monitor` sweep: `9` fails with 48 errors, `10` passes with 0 errors) overlaps drain with compute, cutting `p6` cycles by **−8.3%** (**−23.2%** on $K=3$).
4. **Early Phase 3 & Bottom-Row Aggregation (`controller.v`, `image_reader.v`)**:
   - For $N > 32$, compute begins on Unit 0 as soon as `first_unit_done` pulses while `input_loader` fills Unit 1 concurrently (saving ~512 cycles per $N=64$ job).
   - When the bottom output row has height `last_sz <= 4`, full-width tiles (`bc < nb - 1`) are packed horizontally across all 8 PE rows (`map_lane`), collapsing up to 7 narrow-height passes into 1 (saving ~1,950+ cycles on `p6` $K=16$).
   - Combined cycle optimizations cut the reference workload (`p6`) from **25,775 → 20,251 cycles (−21.4%)** (including +2 cycles/job from the timing pipeline registers `mux_q` and `st2_data`).
5. **Timing, Area & Power Circuit Optimizations (`fast_arith.v`, `clk_gate.v`, `hold_delay.v`, `output_stage.v`, `output_streamer.v`, `scaler.v`, `input_loader.v`)**:
   - **Critical path fixes**: 2-stage pipelined `scaler.v` + precomputed `job_bias` (breaks `23.1 ns` path); precomputed `input_loader.v` row constants (breaks `22.7 ns` path); 100% registered SRAM read interfaces in `kernel_feeder.v` and `output_streamer.v` plus a clock-gated `st2_data` capture register (`5`-entry FIFO) removing combinational muxes from the falling-edge `u_osram/dout1` half-cycle path; registered `mux_q` + local per-lane `scale_q` in `output_stage.v` (breaks the `mux_director` and `job_M` fanout bottleneck); registered `req_q` in `kernel_gate.v`.
   - **Custom arithmetic (`fast_arith.v`)**: Fused 9-row 4-stage Dadda CSA MAC + **24-bit Brent-Kung parallel-prefix adder** (`brent_kung_24`: 55 prefix operators vs 170 in Kogge-Stone — 3.1× fewer prefix gates across 64 PEs, 0 extra pipeline FFs) inside `dadda_mac_8x8_24`, and `dadda_mul_24x8` + **32-bit Brent-Kung adder** (`kogge_stone_32`) in all 4 scalers.
   - **Power & Clock Tree (`clk_gate.v`, `systolic_array.v`, `conv_accel.v`)**: Removed redundant operand-isolation AND trees on PE/scaler datapaths (all target registers are already ICG clock-gated, removing 2,560+ AND gates); collapsed 64 per-PE `reg_clk` ICGs into **8 shared per-row `u_row_cg` ICGs** (`EXT_REG_CLK=1`, cutting CTS clock roots from 153 to 97 and total ICGs to **103** `sky130_fd_sc_hd__dlclkp_4`); drove `u_array.pipe_en` from a 5-bit self-clearing `array_drain_cnt` (`5'd31` on `start_pass || kf_busy`) in `conv_accel.v` so every ICG cleanly idle-gates during STA (**11.67 mW** typical Base power).
   - **Port-Hold & Reset-Removal Closure (`hold_delay.v`, `conv_accel.v`)**: 3-stage `dlygate4sd3_1` `u_hold_dly` on all 60 functional inputs (`RSZ_DONT_TOUCH_RX`) + 2-stage `u_rst_dly` on `rst_n` followed by a touchable `sky130_fd_sc_hd__buf_4 u_rst_root` (`ifdef SYNTHESIS`) so OpenROAD builds a balanced 5,465-sink reset tree while closing all 9-corner hold checks at `CLOCK_PERIOD = 9.5 ns` / `11.0 ns`.

### Mapping, Tiling & Large Kernels
- **Mapping**: PE(r,c) computes `out[R0+r][C0+c]` (output-stationary). Lane r of `row_feeder` streams input rows `R0+r+i` (i = 0..K−1), L pixels each, from column C0. Column c of `kernel_feeder` streams the K² weights with a `2c`-cycle skew. Pixel n+c and weight n then meet in PE(r,c) at cycle `s+4+n+r+2c`: an exact match for every (r, c, n). The cycle-by-cycle contract is in [`architecture/base_design.md` §3.2](architecture/base_design.md).
- **Tiling**: the S×S output is cut into `nb × nb` tiles of up to 8×8 (`nb = ⌈S/8⌉ ≤ 8`), origin `(8·br, 8·bc)`. Edge tiles are `sr × sc` with `sr, sc = min(8, S − origin)`. Unused lanes and columns are not loaded or started.
- **Large kernels (K up to 16)**: a pass streams all K² weights. There is no partial-sum storage and no multi-pass accumulation, because the largest sum is 16²·255² = 16,646,400 = 0xFE0100, which fits in the 24-bit PE accumulator. A pass lasts about `K·L` cycles with `L = ⌈(sc+K−1)/4⌉·4`. Kernel rows are separated by `L − K` idle (`FF0000`) cycles, so every kernel row starts on an image-word boundary.
- **Row aggregation**: when the last tile row has height `last_sz ≤ 4`, up to `⌊8/last_sz⌋` horizontally adjacent full-width tiles share one pass. The 8 PE rows are split into groups, and `map_lane` in both `controller.v` and `image_reader.v` gives each group its column offset and row. For K=16 on N=64, this turns 7 thin passes into 1.

### Controller (`controller.v`)
- **Job accept**: config is latched on `start && ready`. `job_bias = s ? 2^(s−1) : 0` is computed once per job, so the scaler only adds it. Base build: `ready = 1` only while fully idle.
- **Issue side `(br, bc)`**: a new pass starts only when **all** of these hold:
  - the image rows it needs are loaded (`tile_max_row < 32` needs only unit 0, which gives Early Phase 3);
  - fewer than 2 passes are in flight;
  - `image_reader.pipe_busy = 0` and `kernel_feeder.col0_busy = 0`;
  - output half `br % 2` is free (`br < freed + 2`);
  - at least `GAP_END = 10` cycles have passed since the last `k_end0` (`GAP_SHORT = 14` before a K=2, sc ≤ 3 pass).

  The two gap values are the minimum that keeps a new pass's first weight from reaching a PE on its drain cycle. A sweep with `tb_top_monitor` showed monitor errors for `GAP_END` 6..9 and none at 10.
- **Write side `(wbr, wbc, pv)`**: follows the drained sums out of `output_stage` into `output_sram`, 4 pixels per word, with byte enables for the edge columns. When a block row is complete, it pushes it to `output_streamer`. The streamer's `blk_done` frees the half (`freed`).
- **Clock enable**: `controller.array_clk_en = (run_state == RS_RUN) && (start_pass || inflight != 0)` gates peripheral logic, while `conv_accel.array_drain_cnt` (5-bit self-clearing counter reloaded to `5'd31` on `start_pass || kf_busy`) drives `u_array.pipe_en` across the full drain latency of every pass and guarantees zero idle toggling.
- **Overlapped build (`+define+OVERLAPPED`)**: adds one pending-job slot (`pend_*`), dynamic 2 KB image-unit ping-pong, dual-bank `kernel_sram` partitioning, `allow_second_unit` backpressure, and early `ready` assertion while the current job computes. See [`architecture/overlapped_design.md`](architecture/overlapped_design.md).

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

## 3. Flip-Flop Inventory by Block (from synthesis)

Counts are taken directly from LibreLane 3.0.14 Yosys synthesis (`06-yosys-synthesis/reports/stat.rpt`) of the submitted runs (`ppa_v3_champ_final` for Base and `ppa_v3_ovl_safe_final` for Overlapped) and match `design__instance__count__class:sequential_cell` in [`final/metrics.json`](../final/metrics.json) and [`final_overlapped/metrics.json`](../final_overlapped/metrics.json) exactly:

| Block / Module | FFs (Base) | FFs (Overlapped) | What each block stores |
| :--- | ---: | ---: | :--- |
| `systolic_array` (64 × `pe`) | **3,776** | **3,776** | Per PE: 24b `acc`, 24b `bus_out`, 4b `director`, 8b `x_out` (60). Column-7 `x_out` has no consumer: 64 × 60 − 8 × 8 = 3,776 |
| `output_streamer` | **272** | **272** | 5 × 33b output FIFO, 32b `st2_data` SRAM capture flop, 24b repacking carry, row/word/stage-0..2 control, registered SRAM read pins |
| `scaler` (× 4) | **262** | **262** | 32b `prod_r` + 33b `s1_scaled` per lane; shared valid pipeline enables after synthesis merging |
| `row_feeder` (8 lanes) | **256** | **256** | 8 × 32-bit pixel shift registers (one word per lane; zero bulk line buffering) |
| `kernel_feeder` | **223** | **225** | `kreg0` (32b), `kbuf` (32b), column skew pipes (14 × 8b + 14b), latched K/gap/cols, word counters, registered SRAM read pins |
| `image_reader` | **155** | **156** | Lane-0 `(i, q)` counter, pass config, pipeline delay lines (`act_d`, `pid_d`, `rdw_d`, `i_d`, `qw_d`), registered SRAM/load outputs |
| `input_loader` | **148** | **151** | FSM, precomputed per-job row constants, 24b row-aligner carry, registered SRAM write outputs |
| `kernel_gate` (× 8) | **128** | **128** | 16 bits per column: element, gap, and row counters + active flag + registered `req_q` |
| `output_stage` | **105** | **105** | 96b drain-mux pipeline register (`mux_q`) + 8b local `scale_q` + 1b `scaler_en_q` (all gated by `mux_clk`) |
| `controller` | **96** | **169** | Job config + bias, issue `(br, bc)` and write `(wbr, wbc, pv)` counters, `inflight`, `since_end`, `freed`; Overlapped adds the `pend_*` job slot & unit/bank state (+73 FFs) |
| `shifter` (× 4) | **32** | **32** | 8b clamped/rounded output pixel per lane (4 × 8b) |
| `mux_director` | **5** | **5** | 5-bit drain-mux director counter |
| `conv_accel` | **5** | **5** | 5-bit self-clearing `array_drain_cnt` driving `u_array.pipe_en` |
| `image_sram` / `output_sram` wrappers | **2** | **2** | `rd0_unit_q`, `rd1_unit_q` (1b read-bank select delay per port) |
| **Total (Yosys `stat.rpt` & `metrics.json`)** | **5,465** | **5,544** | Base: `4,777 dfrtp_1 + 523 dfstp_2 + 165 dfxtp_1` · Overlapped: `4,854 + 525 + 165` (+79 FFs, +1.45%); **103** `dlclkp_4` ICGs in both. Zero bulk data in FFs. |

---

## 4. Physical Implementation, Library Fix & Signoff Waivers

### 4.1 OpenRAM `.lib` Fix & Extrapolated-Slew Side Effect
- **Required Fix**: Per `docs/project.pdf` (Memory section), local copies of both OpenRAM `.lib` files are stored in [`config/lib/`](../config/lib/) with `max_transition` on `addr0`, `addr1`, and `wmask0` relaxed from `0.04 ns` to the OpenRAM PR #306 default of `0.5 ns` (avoiding OpenROAD error `RSZ-0090`). Both [`config/config.json`](../config/config.json) and [`config/config_overlapped.json`](../config/config_overlapped.json) reference these local copies using relative `dir::lib/...` paths.
- **Side Effect**: The vendor `.lib` lookup tables only characterize input transitions up to `0.04 ns`; slower signal slews above `0.04 ns` are therefore linearly extrapolated by OpenSTA during static timing and power analysis.

### 4.2 Flow Checks, Default SDC & Signoff Evidence
Every LibreLane 3.0.14 check was run to completion with **0 flow errors** and **0 waivers required** on both submitted designs, using LibreLane's unmodified default SDC (zero forbidden SDC/timing-constraint keys; verified in [`final/sdc/conv_accel.sdc`](../final/sdc/conv_accel.sdc) with `period 9.5 ns`, `io_delay 1.9 ns (20%)`, `clock_uncertainty 0.25 ns` and [`final_overlapped/sdc/conv_accel.sdc`](../final_overlapped/sdc/conv_accel.sdc) with `period 11.0 ns`, `io_delay 2.2 ns (20%)`, `clock_uncertainty 0.25 ns`):

| Signoff Check | Base (`final/metrics.json`) | Overlapped (`final_overlapped/metrics.json`) | Status |
| :--- | :---: | :---: | :---: |
| **Detailed Route DRC** (`route__drc_errors`) | `0` | `0` | **PASS** |
| **Magic DRC** (`magic__drc_error__count`) | `0` | `0` | **PASS** |
| **KLayout DRC** (`klayout__drc_error__count`) | `0` | `0` | **PASS** |
| **Netgen LVS** (`design__lvs_error__count`) | `0` | `0` | **PASS** |
| **Antenna Check** (`nets / pins`) | `0 / 0` | `0 / 0` | **PASS** |
| **GDS XOR** (`design__xor_difference__count`) | `0` | `0` | **PASS** |
| **Typical Setup Violations** (`nom_tt / max_tt / min_tt`) | `0 / 0 / 0` (`+0.816 / +0.577 / +1.063 ns`) | `0 / 0 / 0` (`+1.370 / +1.081 / +1.685 ns`) | **PASS** |
| **All-Corner Hold Violations** (all 9 PVT corners) | `0` (worst `+0.038 ns` at `max_ff`) | `0` (worst `+0.101 ns` at `nom_ff`) | **PASS** |

- **Magic DRC Configuration (`"MAGIC_DRC_USE_GDS": true` + `"MAGIC_DRC_MAGLEFS"`)**:
  - Checking raw flattened OpenRAM bitcells in Magic triggers millions of false foundry-SRAM-rule errors (16.4M in our Dec 9 baseline), while `MAGIC_DRC_USE_GDS: false` reports 1,318 false `nwell.4` errors on abstract outlines.
  - Both configs check the full design GDS while substituting the PDK's official Magic macro abstracts (`pdk_dir::libs.ref/sky130_sram_macros/maglef/*.mag`). All standard cells, macro pin connections, and routing are checked with **`0` Magic DRC errors**, while **KLayout DRC** independently checks the complete un-abstracted GDS (macros included) with **`0` errors**.
- **Max Slew / Max Capacitance / Max Fanout Warnings (non-blocking STA warnings)**:
  - **Base (`final/`)**: at `nom_tt_025C_1v80`, `1,186` max-slew (worst `2.17 ns` vs `0.75 ns` on `u_osram.u_sram/din0[28]`), `107` max-cap (worst `0.374 pF` vs `0.200 pF`), and `112` max-fanout (worst `16` vs `10`); summed across all 9 corners: `18,969` max-slew and `194` max-cap.
  - **Overlapped (`final_overlapped/`)**: at `nom_tt_025C_1v80`, `1,386` max-slew (worst `1.93 ns` vs `0.75 ns`), `112` max-cap (worst `0.362 pF` vs `0.200 pF`), and `101` max-fanout (worst `18` vs `10`); summed across all 9 corners: `19,255` max-slew and `210` max-cap.
  - **Mitigation & Impact**: Both configs exclude `_1` weak drivers (`config/lib/no_synth_hd.cells`), retain LibreLane's 20% slew/cap resizer margins, and keep stdcell utilization moderate (`36.4%` / `36.9%`, `PL_TARGET_DENSITY_PCT: 55`). The remaining warnings occur predominantly on long macro `din0` routes and `dont_touch` hold-delay pins; setup is closed across all typical corners (`+0.577 ns` to `+1.685 ns` margin) and hold is closed across all 9 PVT corners.

---

## 5. PPA Evaluation & Overlapped Bonus Comparison

### Timing & Power Closure Strategy (`CLOCK_PERIOD = 9.5 ns` Base / `11.0 ns` Overlapped)
Post-PnR path analysis of early 24 ns and 15 ns runs identified four structural bottlenecks that we resolved systematically (all runs logged in [`results/tuning_log.md`](../results/tuning_log.md)):

1. **Half-cycle SRAM capture (`u_osram/dout1` → `output_streamer`)**: OpenRAM launches `dout1` on the falling edge (`slack = P/2 − d_comb`). Inserting a clock-gated `st2_data` register directly on `rd_data` (expanding the output FIFO from 4 to 5 entries) reduced combinational depth on the half-cycle path to zero muxes, enabling `CLOCK_PERIOD` down to `9.5 ns`.
2. **Full-cycle datapath (`PE MAC`, `output_stage`, `kernel_gate`)**: Replacing Kogge-Stone with Brent-Kung prefix adders (`brent_kung_24/32`), removing redundant operand-isolation AND trees, registering `mux_q` + local per-lane `scale_q` in `output_stage.v`, and registering `req_q` in `kernel_gate.v` cut the longest typical full-cycle path from `13.6 ns` to **`8.684 ns`**.
3. **All-corner input hold & reset removal (`hold_delay.v`)**: Shrinking `CLOCK_PERIOD` shrinks the 20% SDC input delay while slow-corner clock insertion stays ~1 ns. Placing `u_hold_dly` (`STAGES=3`, 60 functional inputs) and `u_rst_dly` (`STAGES=2`) + touchable `u_rst_root` (`buf_4`) closed all 9-corner hold checks with `+0.038 ns` (Base) and `+0.101 ns` (Overlapped) worst-case margin without exploding internal hold-buffer counts.
4. **PnR & Power Tuning (`config/config.json`)**: Targeting `RSZ_CORNERS` to `*tt*` + `*ff*` (matching typical-corner setup evaluation + all-corner hold closure), excluding giant delay cells (`clkdlybuf4s*`, `dlymetal6s*`), enabling `RUN_POST_GRT_RESIZER_TIMING: true`, using `DIODE_ON_PORTS: "in"` + 5/8 antenna iterations, and driving `u_array.pipe_en` from `array_drain_cnt` delivered **0/0/0/0/0/0/0 CLEAN** signoff at **`11.67 mW`** (**`2.052 µJ`** on `p6`).

### Official PPA Scorecard (`nom_tt_025C_1v80`, Reference Workload `p6`)
All grading metrics follow `docs/project.pdf` (pp. 30–31), read directly from `final/metrics.json` and `final_overlapped/metrics.json`:
- **Effective Clock Period**: $T_{\text{eff}} = \text{CLOCK\_PERIOD} - \text{timing\_\_setup\_\_ws\_\_corner:nom\_tt\_025C\_1v80}$
- **PPA Area**: `design__instance__area__stdcell + design__instance__area__macros` *(die area excluded)*
- **Time**: $\text{cycles}_{p6} \times T_{\text{eff}}$ &nbsp;|&nbsp; **Energy**: $\text{power\_\_total} \times \text{Time}$

| Metric | Baseline Signoff (Dec 9) | Submitted Base (`final/`, `ppa_v3_champ_final`) | Submitted Overlapped (`final_overlapped/`, `ppa_v3_ovl_safe_final`) |
| :--- | ---: | ---: | ---: |
| **`CLOCK_PERIOD` (Default SDC)** | `25.00 ns` | **`9.50 ns`** | **`11.00 ns`** |
| **Effective Clock ($T_{\text{eff}}$, typical)** | `14.316 ns` (`69.85 MHz`) | **`8.684 ns`** (`115.15 MHz`, **−39.3%**) | **`9.630 ns`** (`103.84 MHz`) |
| **PPA Area (stdcell + macros)** | `1.5705 mm²` (`0.6200 + 0.9505`) | **`1.4587 mm²`** (`0.5082 + 0.9505`, **−7.1%**) | **`1.4657 mm²`** (`0.5152 + 0.9505`, `+0.48%` vs Base) |
| **Die Area / Stdcell Utilization** | `2.400 mm²` / `44.4%` | `2.400 mm²` / `36.4%` (`77,744` cells) | `2.400 mm²` / `36.9%` (`79,125` cells) |
| **Total Power (`power__total`, typical)** | `30.81 mW` | **`11.67 mW`** (`int 6.36 \| sw 5.25 \| leak 55.6 µW`) | **`77.87 mW`** (`int 46.22 \| sw 31.60 \| leak 55.6 µW`)* |
| **Ref Workload (`p6`) Cycles** | `25,775` (`5,223 + 20,552`) | **`20,251`** (`3,266 + 16,985`, **−21.4%**) | **`19,674`** batch total (**−578 cyc** vs Base `20,252`) |
| **Ref Workload (`p6`) Time** | `0.3690 ms` | **`0.1759 ms`** (**−52.3%**) | `0.1895 ms` (batch wall-clock) |
| **Ref Workload (`p6`) Energy** | `11.367 µJ` | **`2.052 µJ`** (**−81.9%**) | `14.754 µJ` (batch) |
| **Signoff (DRC / LVS / Ant / XOR / Hold)** | Raw Magic DRC noise | **`0 / 0 / 0 / 0 / 0 CLEAN`** | **`0 / 0 / 0 / 0 / 0 CLEAN`** |

*\*Note on Overlapped vectorless power: OpenSTA's vectorless activity propagation estimates `77.87 mW` on the Overlapped netlist because the concurrent pending-job controller and dual-bank SRAM preloading logic introduce additional active-mode control paths; silicon area overhead of the Overlapped bonus is only **`+0.0070 mm²` (`+0.48%`)** and **`+79` flip-flops (`+1.45%`)**.*

### Overlapped Bonus — Batch Total Cycles Comparison (Base vs. Overlapped)
Measured from the **first job acceptance** (`start && ready` of Job 0) to the **last job `done`** across multi-job batches (`docs/project.pdf` pp. 26 & 31):

| Multi-Job Batch Test | Jobs in Batch | Base Batch Total Cycles | Overlapped Batch Total Cycles | Cycles Saved | Speedup |
| :--- | :--- | ---: | ---: | ---: | ---: |
| `p4` (public) | 3 jobs (`16/2`, `40/7`, `16/3`) | `3,247` | **`3,011`** | **−236** | **−7.3%** |
| `p6` (public ref) | 2 jobs (`64/3`, `64/16`) | `20,252` | **`19,674`** | **−578** | **−2.9%** |
| `b01_big_small` | 5 mixed jobs (`64/3`..`33/8`) | `23,128` | **`22,438`** | **−690** | **−3.0%** |
| `e08_short_passes` | 8 small-image jobs | `3,006` | **`2,216`** | **−790** | **−26.3%** |
| `r02_all_shifts` | 11 jobs (`s = 0..31`) | `5,609` | **`4,549`** | **−1,060** | **−18.9%** |
| `r03_scales` | 6 jobs (`M = 1..255`) | `1,649` | **`1,304`** | **−345** | **−20.9%** |

On `p6`, Job 1 (`N=64, K=16`) preloads its 64-word kernel and first 32 image rows (`512` words) into the alternate kernel bank and freed 2 KB image unit while Job 0 (`N=64, K=3`) finishes computing rows `32..63`, saving **578 cycles** with zero protocol or memory-bank conflicts. On short multi-job batches (`e08_short_passes`, `r02_all_shifts`, `r03_scales`), hiding inter-job load latency saves **18.9%–26.3%** of total batch cycles.

---

## 6. Team Contributions

- **Ali Tharwat Ali Ahmed (`91240474`)** — **Core Array, Arithmetic & Cycle Simulator**: `pe.v`, `systolic_array.v`, `fast_arith.v` (`dadda_mac_8x8_24`, `dadda_mul_24x8`, `brent_kung_24`, `kogge_stone_32`), `clk_gate.v`, cycle-accurate simulator.
- **Ali Tharwat Ali Ahmed (`91240474`)** — **Subteam 1 (Input Stream → Systolic Array)**: `input_loader.v`, `kernel_sram.v`, `image_sram.v`, `image_reader.v`, `row_feeder.v`, `kernel_gate.v`, `kernel_feeder.v`, plus unit & integration testbenches (`tb_input_loader`, `tb_input_srams`, `tb_image_reader`, `tb_feeders`, `tb_input_to_array`).
- **Ali Tharwat Ali Ahmed (`91240474`)** — **Subteam 2 (Systolic Array → Output Stream)**: `mux_director.v`, `scaler.v`, `shifter.v`, `output_stage.v`, `output_sram.v`, `output_streamer.v`, plus unit testbenches (`tb_scaler`, `tb_output_stage`, `tb_output_sram`, `tb_output_streamer`).
- **Ali Tharwat Ali Ahmed (`91240474`)** — **Integration, Controller, Physical Flow & Verification**: `controller.v` (Base + `OVERLAPPED`), `conv_accel.v`, `hold_delay.v`, `tb_top_monitor.v`, `scripts/test_and_report.py`, `Makefile`, `config/config*.json`, LibreLane 3.0.14 PnR/signoff tuning, GLS, and documentation suite.

*(Teammates: replace the three placeholder names/IDs above with your own names and student IDs before zipping for submission.)*

---

## 7. Verification Summary & Submission Status

Both [`final/`](../final/) (Base) and [`final_overlapped/`](../final_overlapped/) (Overlapped Bonus) are packaged directly from the final clean LibreLane 3.0.14 runs (`ppa_v3_champ_final` and `ppa_v3_ovl_safe_final`) matching the submitted Verilog-2005 RTL and configurations, with `odb/`, `mag/`, `mag_gds/`, and `klayout_gds/` stripped and `gds/conv_accel.gds.gz` compressed per the submission FAQ:

- **Unit & subsystem testbenches (`make unit`)**: **11/11 PASS** (`tb_pe`, `tb_systolic_array`, `tb_input_loader`, `tb_input_srams`, `tb_image_reader`, `tb_feeders`, `tb_input_to_array`, `tb_scaler`, `tb_output_stage`, `tb_output_sram`, `tb_output_streamer`). See [`results/unit_tests.md`](../results/unit_tests.md).
- **Base RTL + Protocol Monitor (`make rtl-all`)**: **147/147 jobs PASS** across all 25 test suites (6 public + 19 custom stress suites in `tests/mine/`), `538,032` cycles, **0** `tb_top_monitor` errors. See [`results/rtl_tests.md`](../results/rtl_tests.md).
- **Base Gate-Level Simulation (`make gls-all`)**: **147/147 jobs PASS** on [`final/nl/conv_accel.nl.v`](../final/nl/conv_accel.nl.v) (`538,032` cycles — bit-exact and cycle-exact match to RTL, **0** interface errors). See [`results/gls_tests.md`](../results/gls_tests.md).
- **Overlapped RTL + Protocol Monitor (`make rtl-ovl-all`)**: **147/147 jobs PASS** across all 25 test suites with active inter-job overlapping, **0** `tb_top_monitor` errors (including zero SRAM bank/unit conflict violations). See [`results/rtl_overlapped_tests.md`](../results/rtl_overlapped_tests.md).
- **Overlapped Gate-Level Simulation (`make gls-ovl-all`)**: **147/147 jobs PASS** on [`final_overlapped/nl/conv_accel.nl.v`](../final_overlapped/nl/conv_accel.nl.v) (`614,458` cycles — bit-exact and cycle-exact match to Overlapped RTL, **0** interface errors). See [`results/gls_overlapped_tests.md`](../results/gls_overlapped_tests.md).
- **Arithmetic Exhaustive Check**: `dadda_mac_8x8_24`, `dadda_mul_24x8`, `brent_kung_24`, and `kogge_stone_32` verified against `*`/`+` across all 65,536 `(a, b)` pairs × 4 operand patterns (**0** mismatches).
- **Coverage (`tests/mine/`)**: Edge sizes (`S = 1`, `S = 63`, `N % 4 ≠ 0`), **every output size `S = 1..63`** (`b03_all_sizes`, covering all row-aggregation heights `1..8`), maximum sums (`0xFE0100`), all shifts (`0..31`) and scales (`1..255`), random/long input & output stalls, and back-to-back mixed-size jobs with stale SRAM data.
- **Submission Compliance (`make check-sub`)**: Verified **0 FAILs** (relative paths in `rtl/files*.f` and `config/config*.json`, zero forbidden SDC overrides, patched `.lib` files, `final/` and `final_overlapped/` properly packaged with `conv_accel.gds.gz` and matching ICG netlists).
