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
   - Combined cycle optimizations cut the reference workload (`p6`) from **25,775 → 20,249 cycles (−21.4%)**.
5. **Timing & Power Circuit Optimizations (`fast_arith.v`, `clk_gate.v`, `scaler.v`, `input_loader.v`)**:
   - **Critical path fixes**: 2-stage pipelined `scaler.v` + precomputed `job_bias` (breaks `23.1 ns` path); precomputed `input_loader.v` row constants (breaks `22.7 ns` path); 100% registered SRAM read interfaces in `kernel_feeder.v` and `output_streamer.v` (breaks `19.2 ns` path).
   - **Custom arithmetic**: Fused 9-row 4-stage Dadda CSA MAC + 24-bit Kogge-Stone adder (`dadda_mac_8x8_24`) in all 64 PEs (0 extra pipeline FFs) and `dadda_mul_24x8` + `kogge_stone_32` in all 4 scalers.
   - **Power**: Operand isolation on idle PE/scaler datapaths + depth-1 `sky130_fd_sc_hd__dlclkp_4` ICG clock gating across PEs, feeders, scalers, shifters, and all 4 SRAM macros.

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
- **Clock enable**: `array_clk_en = start_pass || inflight != 0` gates the whole PE array when no pass is in flight.
- **Overlapped build**: adds one pending-job slot (`pend_*`), the image-unit and kernel-bank ping-pong, and `ready` while the current job is still computing. See [`architecture/overlapped_design.md`](architecture/overlapped_design.md).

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

The counts are from Yosys 0.62 (`synth -top conv_accel -flatten`, `-DSYNTHESIS`) on the current RTL, with each flip-flop assigned to the RTL file it came from. That is the same Yosys version and the same flattening that LibreLane 3.0.14 uses. The LibreLane `stat` report may differ by a few cells; after the final run, copy its total from `runs/<tag>/*-yosys-synthesis/reports/stat.rpt` into the last row.

| Block / Module | FFs (Base) | FFs (Overlapped) | What each block stores |
| :--- | ---: | ---: | :--- |
| `systolic_array` (64 × `pe`) | **3,776** | 3,776 | Per PE: 24b `acc`, 24b `bus_out`, 4b `director`, 8b `x_out` (60). The 8 PEs of column 7 have no `x_out` consumer, so 64 × 60 − 8 × 8 = 3,776 |
| `row_feeder` (8 lanes) | **256** | 256 | 8 × 32-bit pixel shift registers (one word per lane) |
| `scaler` (× 4) | **262** | 262 | 32b `prod_r` + 33b `s1_scaled` per lane; the enables are shared after merging |
| `kernel_feeder` | **231** | 233 | `kreg0` (32b), `kbuf` (32b), column skew pipes (14 × 8b + 14b), latched K/gap/cols, word counters, registered SRAM pins |
| `kernel_gate` (× 8) | **112** | 112 | 14 bits per column: element, gap and row counters + active flag |
| `output_streamer` | **200** | 200 | 4 × 33b output FIFO, 24b re-packing carry, row/word counters, registered SRAM read pins |
| `image_reader` | **155** | 156 | Lane-0 `(i, q)` counter, pass config, delay lines (`act_d`, `pid_d`, `rdw_d`, `i_d`, `qw_d`), registered SRAM/load outputs |
| `input_loader` | **148** | 151 | FSM, per-job constants, 24b row-aligner carry, registered SRAM write outputs |
| `controller` | **96** | 168 | Job config + bias, issue `(br, bc)` and write `(wbr, wbc, pv)` counters, `inflight`, `since_end`, `freed`; overlapped adds the `pend_*` job slot and unit/bank state |
| `shifter` (× 4) | **33** | 33 | 8b saturated pixel per lane + shared `pix_valid` |
| `mux_director` | **5** | 5 | 5b director counter |
| `image_sram` / `output_sram` wrappers | **2** | 2 | `rd0_unit_q`, `rd1_unit_q` (`output_sram.rd_vld` has no consumer and is removed) |
| **Total** | **5,276** | **5,354** | No bulk data in flip-flops: kernel, image and output all live in SRAM |

The old `final/` run (Dec 9, before clock gating and the cycle optimizations) had 4,992 FFs. It does not describe the current RTL; see §7.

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
- **Magic DRC (`"MAGIC_DRC_USE_GDS": true` + `"MAGIC_DRC_MAGLEFS"`)**: the two easy settings both give false errors:
  - **Full macro GDS**: Magic flattens the OpenRAM bitcells, which use foundry SRAM rules that Magic's logic deck does not know. Result: **16,405,983** errors, all inside the unmodified PDK macros (Dec 9 run).
  - **`MAGIC_DRC_USE_GDS: false` (LEF abstracts)**: the abstracts have no well taps, so Magic reports **1,318 `nwell.4`** ("N-well not contacted") errors on the macro outlines (`opt1` run).
  - **Configured fix (both configs)**: read the design from GDS, but replace the two SRAM macros with the PDK's own Magic abstract views (`pdk_dir::libs.ref/sky130_sram_macros/maglef/*.mag`). The standard cells and all routing, including the macro pin connections, are fully checked, and the bitcell internals are not reported. **KLayout DRC** checks the complete GDS, macros included, with **0 errors**.
  - **Evidence to record from the final run**: `magic__drc_error__count` in `final/metrics.json`. If it is not 0, list the remaining rule names here with the reason they are waived.
- **Max Slew / Max Cap Warnings (not errors)**:
  - The baseline run reported **18,729** max-slew and **120** max-cap warnings over all corners. The `opt1` run reported **895** max-slew, **129** max-cap and **179** max-fanout at the typical corner. Most max-slew warnings are on the SRAM `din0` pins (up to 1.76 ns against the 0.75 ns limit), driven by long routes into the macros.
  - These are STA warnings, not signoff failures: setup and hold are met at every corner, and the SRAM pins are timed with the extrapolated tables described in §4.1.
  - If needed, `"RUN_POST_GRT_DESIGN_REPAIR": true` (experimental in LibreLane 3.0.14) re-buffers these nets after global routing.

---

## 5. PPA Evaluation & Overlapped Bonus Comparison

### Choice of `CLOCK_PERIOD` (15 ns) and the critical-path fix
The numbers come from post-PnR STA of the overlapped run (`final_ovl2`, `CLOCK_PERIOD` = 24 ns, typical corner). There are three kinds of setup path:

| Path kind | Example | Delay | Graded period it implies |
|---|---|---|---|
| **SRAM `dout` → flop (half cycle):** the OpenRAM model launches `dout` on the **falling** edge | `u_osram.u_sram` → streamer | slack = P/2 − 2.8 | P/2 + 2.8 |
| **Flop → flop (full cycle)** | scaler `en` → isolated multiplier inputs | **13.6 ns** | 13.6 |
| | PE `bus_in` → MAC → `acc`; feeder gate → PE | 10.2 ns | 10.2 |
| **Flop → output port:** the default IO delay is 20 % of P | `in_ready`, `out_data` | slack = 0.8·P − 8.4 / 7.4 | 0.2·P + 8.4 / 7.4 |

So T_eff = P − WS = max(P/2 + 2.8, longest full-cycle path, 0.2·P + 8.4).

Fixes applied for the 15 ns flow (all behaviour-neutral or with the extra latency absorbed; 11/11 unit and 25/25 system tests pass in both builds, 0 monitor errors):

1. **Scaler operand isolation removed (`scaler.v`).** The 13.6 ns path: the scaler `en` fanned out to 4 × 95 AND gates through slow fanout buffers. The result registers are already clock-gated by the same enable, so the isolation never changed a stored value.
2. **Register between the drain mux and the scalers (`output_stage.v`).** After fix 1, the longest path in run `t1_clk15` was `mux_director.director_reg` → 96-bit drain mux → 24 × 8 multiplier → `prod_r` (about 11.1 ns). The mux output and `scaler_en` are now registered (`mux_q`, clock-gated by `scaler_en`). Output-stage latency goes from 3 to 4 cycles. Only the final drain of each job is on the critical path, so this costs 1 cycle per job: `p6` = 20,249 cycles (was 20,247).
3. **Registered weight request (`kernel_gate.v`).** `req_pop` now comes straight from a flop (`req_q <= pop_next`) instead of the `active && !in_gap` logic. `pop_next` is exactly next cycle's `active && !in_gap`, so behaviour does not change. This shortens the gate → feeder → PE row-0 path.
4. **Input-port hold delays (`hold_delay.v`, `u_hold_dly` in `conv_accel.v`).** At P = 15 ns, run `t1_clk15` met setup at the typical corner with 0 violations, but had **276 hold violations, all at the ss corners and all on input port → first flop paths** (`in_data`, `cfg_*`, `in_valid`, `out_ready`; worst −0.87 ns at `max_ss_100C_1v60`).
   - **Cause:** the SDC input delay is a fraction of P, so it shrinks with P. Meanwhile the slow-corner clock insertion delay (about 1 ns at the clock pin, plus the tree) is fully on the capture side. Internal flop → flop paths do not fail, because the common clock path cancels.
   - **Why not a hold margin:** a global hold margin would buffer over 1,000 internal paths (tried in `clk20_margins`: 6,399 buffers and GRT congestion).
   - **Fix:** each functional input (60 bits; `clk` and `rst_n` excluded) passes through two `sky130_fd_sc_hd__dlygate4sd3_1` cells. That adds about 2 ns at ss, 1 ns at tt and 0.7 ns at ff. `RSZ_DONT_TOUCH_RX` = `.*u_hold_dly.*` stops the resizer from removing them. In RTL simulation, `hold_delay` is a plain wire.

**The choice of P:** the SRAM half-cycle limit equals the remaining full-cycle limit (PE MAC, about 10.2 ns) at P = 2 × (10.2 − 2.8) ≈ 15 ns, so T_eff ≈ 10.3–10.7 ns against 14.9 ns at 24 ns.
- `power__total` is computed at P, so it rises by about 24/15. Energy = power × time therefore rises by about 10 %, while time falls by about 28 %.
- A smaller P barely lowers T_eff, because of the MAC limit, while energy keeps rising (T_eff/P → 1). A larger P makes T_eff grow by P/2.
- All runs are logged in [`results/tuning_log.md`](../results/tuning_log.md).
- **Overlapped build:** `config/config_overlapped.json` must be re-run, because the RTL changes above are shared.

All grading metrics follow `docs/project.pdf` (p. 30–31), evaluated at the typical corner (`nom_tt_025C_1v80`) on the reference workload **`p6` (`N=64, K=3` + `N=64, K=16`)**:
- **Effective Clock Period**: $T_{\text{eff}} = \text{CLOCK\_PERIOD} - \text{timing\_\_setup\_\_ws\_\_corner:nom\_tt\_025C\_1v80}$
- **PPA Area**: `design__instance__area__stdcell + design__instance__area__macros` *(die area excluded)*
- **Time**: $\text{cycles}_{p6} \times T_{\text{eff}}$ &nbsp;|&nbsp; **Energy**: $\text{power\_\_total} \times \text{Time}$

| Metric | Baseline Signoff (`final/` Dec 9) | Current Base (RTL / Pending Phase 4 PnR) | Current Overlapped (`+define+OVERLAPPED`, Phase 4) |
| :--- | ---: | ---: | ---: |
| **Effective Clock ($T_{\text{eff}}$, typical)** | `14.316 ns` (`69.85 MHz`) | *Pending Phase 4 (`final/metrics.json`)* | *Pending Phase 4 (`final_overlapped/metrics.json`)* |
| **PPA Area (stdcell + macros)** | `1.5705 mm²` (`0.6200 + 0.9505`) | *Pending Phase 4* | *Pending Phase 4* |
| **Total Power (`power__total`)** | `30.81 mW` | *Pending Phase 4* | *Pending Phase 4* |
| **Ref Workload (`p6`) Cycles** | `25,775` (`5,223 + 20,552`) | **`20,249`** (`3,265 + 16,984`, **−21.4%**) | **Batch overlap active** *(exact batch total recorded in Phase 4)* |
| **Ref Workload (`p6`) Time** | `0.3690 ms` | *Pending Phase 4* | *Pending Phase 4* |
| **Ref Workload (`p6`) Energy** | `11.367 µJ` | *Pending Phase 4* | *Pending Phase 4* |
| **Verification (RTL / GLS)** | 76/76 RTL · 9/9 GLS | **11/11 unit · 25/25 system tests (6 public + 19 team, 0 monitor errors)** · GLS pending (§7) | **25/25 system tests (0 monitor errors)** · GLS pending |

---

## 6. Team Contributions

- **Core Array, Arithmetic & Cycle Simulator**: `pe.v`, `systolic_array.v`, `fast_arith.v`, `clk_gate.v`, cycle-accurate simulator.
- **Subteam 1 (Input Stream → Systolic Array)**: `input_loader.v`, `kernel_sram.v`, `image_sram.v`, `image_reader.v`, `row_feeder.v`, `kernel_gate.v`, `kernel_feeder.v`, plus unit & integration testbenches (`tb_input_loader`, `tb_input_srams`, `tb_image_reader`, `tb_feeders`, `tb_input_to_array`).
- **Subteam 2 (Systolic Array → Output Stream)**: `mux_director.v`, `scaler.v`, `shifter.v`, `output_stage.v`, `output_sram.v`, `output_streamer.v`, plus unit testbenches (`tb_scaler`, `tb_output_stage`, `tb_output_sram`, `tb_output_streamer`).
- **Integration, Controller, Physical Flow & Verification**: `controller.v` (Base + `OVERLAPPED`), `conv_accel.v`, `tb_top_monitor.v`, `scripts/test_and_report.py`, `Makefile`, `config/config*.json`, LibreLane 3.0.14 PnR/signoff, GLS, and documentation suite.

*(Add each member's name beside their part before submission; the grading asks for "who did what in the team".)*

---

## 7. Verification Summary & Submission Status

- **Unit testbenches** (`make unit`): 11/11 pass: `tb_pe`, `tb_systolic_array`, `tb_input_loader`, `tb_input_srams`, `tb_image_reader`, `tb_feeders`, `tb_input_to_array`, `tb_scaler`, `tb_output_stage`, `tb_output_sram`, `tb_output_streamer`.
- **System tests** (`bash scripts/run_tests.sh [--overlapped]`): 25/25 in both builds (6 public + 19 in `tests/mine`), with **0** `tb_top_monitor` protocol errors. Coverage:
  - edge sizes (S = 1, S = 63, N % 4 ≠ 0);
  - **every output size S = 1..63** (`b03_all_sizes`: every last-tile height 1..8, so every row-aggregation case);
  - largest sums;
  - all shifts and scales;
  - input and output stalls;
  - back-to-back jobs with stale SRAM data.
- **Arithmetic**: `dadda_mac_8x8_24`, `dadda_mul_24x8`, `kogge_stone_24/32` were checked against `*`/`+` for all 65,536 `(a, b)` pairs × 4 accumulator/operand patterns: 0 mismatches.
- **⚠ `final/` is from the Dec 9 baseline run, not from the current RTL.** Its netlist has no clock gates (`dlclkp`), and its metrics are the baseline column of §5. Before submission:
  1. `librelane config/config.json --run-tag final_base` (the run goes to `config/runs/final_base/`);
  2. check that `magic__drc_error__count`, `klayout__drc_error__count`, `design__lvs_error__count` and the setup/hold violation counts are all 0;
  3. `make package RUN=config/runs/final_base` (copies its `final/` → `final/`, gzips the GDS);
  4. `make gls-all` (GLS of `final/nl` on the public and team tests);
  5. fill in §3 (synthesis total) and §5 (PPA) from `final/metrics.json`.

