# conv_accel — Controller and Top Module

| | |
| :--- | :--- |
| **Scope** | Job sequencing and chip integration: `controller`, `conv_accel` (top), `hold_delay`, `clk_gate` |
| **RTL files** | `rtl/controller.v`, `rtl/conv_accel.v`, `rtl/hold_delay.v`, `rtl/clk_gate.v`; file lists `rtl/files.f` (Base), `rtl/files_overlapped.f` (Overlapped, adds `+define+OVERLAPPED`) |
| **Source** | Submitted RTL (`rtl/`, Dec 2026) |
| **Related** | `06_bonus_overlapped_edits.md` for everything under `ifdef OVERLAPPED` |

---

## 1. Top-Level Contract (`conv_accel`)

The port list is fixed by the project handout.

| Group | Port | Dir | Width | Behaviour |
| :--- | :--- | :---: | :---: | :--- |
| Clock / reset | `clk`, `rst_n` | in | 1 | Rising edge; asynchronous active-low reset. `ready`, `done`, `in_ready`, `out_valid` are 0 in reset |
| Config | `cfg_image_size`, `cfg_kernel_size`, `cfg_scale`, `cfg_shift` | in | 7, 5, 8, 5 | `N`, `K`, `M`, `s`; sampled on the accept edge `start && ready` |
| Job control | `start` | in | 1 | Request; held until accepted |
| | `ready` | out | 1 | Job can be accepted. Base: high only while idle (after reset and after `done`) |
| | `done` | out | 1 | 1-cycle pulse after the last output word transfers |
| Input stream | `in_data`, `in_valid`, `in_ready` | in, in, out | 32, 1, 1 | Kernel words then image words, 4 pixels per word, first pixel in bits `[7:0]` |
| Output stream | `out_data`, `out_valid`, `out_ready` | out, out, in | 32, 1, 1 | `⌈S²/4⌉` words, row-major, arbitrary `out_ready` stalls |

Output size is `S = N − K + 1` (1..63).

---

## 2. Top-Level Integration

```
 ports ─▶ hold_delay ─▶ controller ──────────────┬──────────────┬──────────────┐
                           │ start_load           │ start_pass   │ out_wr_*     │ blk_push/done/last_sent
                           ▼                      ▼              ▼              ▼
  in_data ─▶ input_loader ─▶ kernel_sram ─▶ kernel_feeder ─▶ systolic_array ─▶ output_stage ─▶ output_sram ─▶ output_streamer ─▶ out_data
                         └─▶ image_sram ─▶ image_reader + row_feeder ─┘
```

### 2.1 Input hold delays

Input ports reach their first flip-flops before the slow-corner clock arrives. Rather than raising the global hold margin (which would add thousands of buffers on internal paths), delay cells are inserted only on the ports:

| Instance | Width × stages | Signals |
| :--- | :--- | :--- |
| `u_hold_dly` | 60 bits × 3 `dlygate4sd3_1` | `cfg_image_size` (7), `cfg_kernel_size` (5), `cfg_scale` (8), `cfg_shift` (5), `start`, `in_data` (32), `in_valid`, `out_ready` |
| `u_rst_dly` | 1 bit × 2 cells | `rst_n` |
| `u_rst_root` | `sky130_fd_sc_hd__buf_4` (only under `SYNTHESIS`) | Touchable root buffer so the router can build the reset fan-out tree |

The delays are about 2.0 ns at ss, 1.0 ns at tt, 0.7 ns at ff. In simulation `hold_delay` is a plain wire. The flow keeps the cells through `RSZ_DONT_TOUCH_RX = ".*u_hold_dly.*"`.

### 2.2 Wiring notes

- **`k_end0`** is decoded in the top level from column 0 of `w_in`: tag `8'hFF`, `valid`, `end`. It marks the last weight of a pass entering the array and feeds the controller's `since_end` counter.
- **`array_drain_cnt`** (5-bit, self-clearing) is loaded with 31 on `start_pass || kf_busy` and counts down; `pipe_en = start_pass || kf_busy || (array_drain_cnt != 0)`. It keeps the array clock enabled through the entire kernel stream plus the drain (worst case column 0 drain ≤ 23 cycles) and then lets every array ICG idle-gate. The controller also exports `array_clk_en`, but the top level does not use it.
- **`down_pass`** reverses column order of `bus_out` so that column 0 is at `[191:168]` for `mux_director`.
- **Left unconnected**: `kernel_done` and `busy` of the loader, `rd_vld` and `busy` of the output SRAM / streamer.
- **Reset**: every sequential block uses `rst_n_d`, the delayed and buffered reset, asynchronously.

### 2.3 Clock gating

`clk_gate` wraps `sky130_fd_sc_hd__dlclkp_4` under `SYNTHESIS` and a low-transparent latch plus AND in simulation. All ICGs are depth-1 (no nested gating) to keep clock-tree synthesis and hold closure simple. The design totals 103 ICGs (8 row gates and 64 accumulator gates in the array; the rest in SRAM wrappers, feeders, scaler, shifter, mux register, streamer).

---

## 3. Controller Architecture

The controller is a 3-state compute FSM plus decoupled counters, not a large state machine.

| State | Meaning |
| :--- | :--- |
| `RS_IDLE` | No job in the compute slot |
| `RS_RUN` | Passes are issued as data becomes ready; outputs are written |
| `RS_FLUSH` | All passes written; waiting for the streamer to send the last word |

| Counter / tracker | Role |
| :--- | :--- |
| Issue cursor `(br, bc)`, `issued_all` | Which tile pass starts next |
| `inflight` (0..2) | Passes started whose 16 pixel cycles are not all written |
| Write cursor `(wbr, wbc)`, `pv` (0..15) | Which tile is streaming from `output_stage` into `output_sram`; `pv` counts `pix_valid` cycles |
| `freed` | Output blocks released by the streamer (`blk_done` count) |
| `since_end` (saturates at 31) | Cycles since the last column-0 end packet |
| `rows_written` (from `input_loader`, Base) | Image rows stored so far; drives early pass issue and the ring write grant (section 3.4) |
| `img_allow` (Base) | Registered write grant for the 32-row image ring (section 3.4) |
| `run_u0_ready`, `run_u1_ready` (Overlapped) | First image unit (rows 0..31) / second unit loaded |
| `load_active` | Loader busy from accept to `load_done` |

### 3.1 Job accept

On `accept = start && ready` (Base: always starts the running job):

| Derived value | Formula |
| :--- | :--- |
| `S` (`out_size`) | `N[5:0] − K + 1` (works modulo 64, so `N = 64` is handled) |
| `nb_m1` | `(S − 1) >> 3` = `⌈S/8⌉ − 1` |
| `last_sz` | `((S[2:0] − 1) mod 8) + 1`, i.e. 1..8: height and width of the last block |
| `job_bias` | `s == 0 ? 0 : 1 << (s − 1)` (31 bits, computed once) |
| `run_two_units` | `N > 32` (selects the unit ping-pong of the Overlapped build) |

Counters are reset, `job_K`, `job_M`, `job_s`, `job_bias`, `out_size` are latched. The configuration inputs may change right after the accept edge.

### 3.2 Pass issue

`start_pass` is registered (`start_pass <= can_start`). A pass is issued when all of these hold:

| Condition | Purpose |
| :--- | :--- |
| `run_state == RS_RUN`, `!issued_all`, `!start_pass` | Passes remain and none is starting this cycle |
| `data_ready` | Required image rows are loaded: Base `!load_active \|\| tile_max_row < rows_written`; Overlapped unit readiness (section 3.4) |
| `inflight != 2` | At most two passes in flight |
| `!ir_pipe_busy && !kf_col0_busy` | Feeders can accept a new pass |
| `half_free`: `br < freed + 2` | Output half `br mod 2` is free; once started, a pass never stalls |
| `gap_ok`: `since_end ≥ GAP_END` (10), or `≥ GAP_SHORT` (14) if the next pass is short (`K = 2` and `sc ≤ 3`) | Safe spacing between consecutive passes |

On `start_pass` the cursor advances: `bc += i_step` (1, or the aggregated tile count), wrapping to the next `br`; `issue_last` sets `issued_all`.

### 3.3 Pass overlap timing

```
Pass p   : [start_pass] ── compute ── k_end0 @ E ── PE(0,0) drains @ E+15 ── scaler ── 16 writes (done @ E+34)
Pass p+1 :                                  start_pass' @ E+12 ── first weight at PE(0,0) @ E+16
```

With `since_end ≥ 10` and a registered `start_pass`, the next pass begins at `E + 12`, so its first weight reaches each PE exactly one cycle after that PE has drained. Protocol-monitor sweep: `GAP_END = 9` produces 48 PE-overlap errors; `10` produces zero. `GAP_SHORT = 14` is used before the very short `K = 2`, `sc ≤ 3` pass.

### 3.4 Early pass issue and ring write grant

For tile `(br, bc)` the highest image row read is

`tile_max_row = 8·br + tile_vrows + K − 2` (`tile_vrows = last_sz` on the bottom block row, 8 otherwise)

**Base (32-row ring, one image macro).** The pass may start as soon as that row has been written: `data_ready = !load_active || tile_max_row < rows_written`. Computation therefore overlaps the loading of the remaining rows for every `N`, not only `N > 32`.

Image row `r` is stored in slot `r % 32`, so a write must not overwrite a row that a pass still needs. The controller grants writes with a registered signal:

```verilog
ring_ok   = (rows_written < 8*br + 32);            // target slot is free
img_allow <= ring_ok && !ir_rd_busy && !start_pass && !can_start;
```

Compute has priority on port 0. Image reads begin 2 cycles after `start_pass`, so a granted write always completes before the next read uses port 0: no read/write collision on `u_isram.u_sram0`.

**Overlapped (two units, "Early Phase 3", `N > 32`).** If `tile_max_row < 32` the pass needs only the first image unit, so `data_ready = run_u0_ready` (set by `first_unit_done`) and computation overlaps with the loading of rows 32..N−1. Otherwise `data_ready = run_u1_ready` (`load_done`).

### 3.5 Bottom-row aggregation

When the bottom block row has height `last_sz ≤ 4`, several full-width tiles (`bc < nb_m1`) are packed into one pass, using all 8 PE rows:

| `last_sz` | Tiles per pass (`agg_max`) | PE rows used | `map_lane(lane)` → `(grp, sub_row)` |
| :---: | :---: | :---: | :--- |
| 1 | 8 | `cnt × 1` | `(lane, 0)` |
| 2 | 4 | `cnt × 2` | `(lane[2:1], lane[0])` |
| 3 | 2 | `cnt × 3` (≤ 6) | `lane < 3 → (0, lane)`; else `(1, lane − 3)` |
| 4 | 2 | `cnt × 4` | `(lane[2], lane[1:0])` |

The corner tile (`bc == nb_m1`, width `last_sz`) stays a normal pass (`pass_agg_h = 0`), so every aggregated tile has width 8 and identical stream length. The same `map_lane` function exists in `image_reader` (read addresses) and `controller` (output write addresses), so pixels land in the right row and word. On the reference job `p6` (`N = 64`, `K = 16`, `S = 49`, `last_sz = 1`) six narrow passes collapse into one.

### 3.6 Write side

| Output | Value |
| :--- | :--- |
| `out_wr_en` | `pix_run && pe_row < w_rows`, where `pe_row = ~pv[2:0]` |
| `out_wr_row` | `{wbr[0], sub_row}` (half select + row inside half) |
| `out_wr_word` | `{wbc + grp, pv[3]}`: tile column block plus first/second half of the tile |
| `out_wr_byte_en[b]` | `{pv[3], b[1:0]} < w_cols[2:0]` or `w_cols[3]` (width 8): column inside the tile is real |
| `blk_push` | Last pixel cycle of the last tile in a block row |

Per pass there are 16 `pix_valid` cycles (`pv = 0..15`). `inflight` decrements on `last_pix`. When the final pass finishes writing, the FSM goes `RS_RUN → RS_FLUSH`.

### 3.7 Ready, done and job ordering (Base)

- `done = (run_state == RS_FLUSH) && last_sent` (1-cycle pulse).
- `nxt_ready = !nxt_load_active && (nxt_run_state == RS_IDLE)`: `ready` goes high in the cycle after `done` and low as soon as a job is accepted.
- Jobs run back-to-back without reset; each job latches its own configuration.

---

## 4. Controller Outputs by Consumer

| Consumer | Signals |
| :--- | :--- |
| `input_loader` | `start_load`, `load_base_unit`, `load_k_bank`, `allow_second_unit` (Base: this port carries `img_allow`, the ring write grant) |
| `image_reader`, `kernel_feeder` | `start_pass`, `pass_R0`, `pass_C0`, `pass_rows` (`sr`), `pass_cols` (`sc`), `pass_agg_h`, `job_K`, `pass_base_unit`, `pass_k_bank` |
| `output_stage` | `job_M`, `job_s`, `job_bias` (stable for the whole job) |
| `output_sram` | `out_wr_en`, `out_wr_row`, `out_wr_word`, `out_wr_byte_en` |
| `output_streamer` | `out_size`, `blk_push` |
| Inputs | `rows_written` (Base), `first_unit_done`, `load_done`, `ir_busy`, `ir_pipe_busy`, `kf_col0_busy`, `k_end0`, `pix_valid`, `blk_done`, `last_sent` |

---

## 5. Design Decisions

| Decision | Reason |
| :--- | :--- |
| Stall-free passes (Option B) | The controller checks resource availability **before** starting; no stall wiring into 64 PEs |
| Registered ring write grant `img_allow` (Base) | Single image macro with one shared read/write port: compute has priority and writes never collide with reads, with zero arbiter logic |
| Issue side decoupled from write side | Allows two passes in flight and overlaps the drain of one pass with the stream of the next |
| Job constants computed once on accept (`job_bias`, `S`, `nb_m1`, `last_sz`) | Keeps arithmetic off timing-critical paths |
| Delay cells only on ports | Closes all-corner hold without inflating internal hold buffers |
| `ifdef OVERLAPPED` confined to `controller.v` | One RTL base for both builds |

---

## 6. Verification

| Check | Result |
| :--- | :--- |
| `tb_top_monitor` protocol monitor (SRAM half ownership, pass overlap, unit/bank conflicts in Overlapped) | 0 errors in all runs |
| Base RTL regression | 147/147 PASS |
| Base GLS (post-layout netlist) | 147/147 PASS, cycle-exact with RTL |
| Test suites | `p1`–`p6` (public) plus 19 custom suites: all `S = 1..63`, `N mod 4`, shift/scale sweeps, stalls, back-to-back mixed jobs |