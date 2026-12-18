# Stage 05 — Controller, Aggregation & Overlap (Code Walkthrough)

**File covered**: `rtl/controller.v`

---

## 1. Accept-Edge Precomputation (Lines 126–135)

On the rising edge where `accept = start && ready`:
```verilog
wire [5:0]  s_w       = cfg_image_size[5:0] - {1'b0, cfg_kernel_size} + 6'd1;
wire [2:0]  nb_m1_w   = (s_w - 6'd1) >> 3;
wire [3:0]  last_sz_w = {1'b0, (s_w[2:0] - 3'd1)} + 4'd1;
wire [30:0] bias_w    = (cfg_shift == 5'd0) ? 31'd0 : (31'd1 << (cfg_shift - 5'd1));
wire        two_u_w   = (cfg_image_size > 7'd32);
```
- **Why `cfg_image_size[5:0]` works even for $N = 64$**: For $N = 64$ (`7'b1000000`, lower 6 bits = `0`) and $K \in [2, 16]$, 6-bit modular subtraction `0 - K + 1` wraps mod 64 to $64 - K + 1 \in [49, 63]$ — exact in 6 bits!
- **Why `last_sz_w = (s_w[2:0] - 1) + 1`**: Maps `s_w % 8 == 0` cleanly to `4'd8` (not `0`), and `1..7` to `1..7`.
- **Why `bias_w` here (O5)**: Computes the 31-bit barrel shift `1 << (s - 1)` **once per job** instead of inside all 4 scalers on every cycle, breaking the #1 baseline critical path!

---

## 2. Issue Side (`can_start`, Lines 197–222)

```verilog
wire [3:0] tile_vrows        = (br == nb_m1) ? last_sz : 4'd8;
wire [6:0] tile_max_row      = {1'b0, pass_R0} + {3'd0, tile_vrows} + {2'd0, job_K} - 7'd2;
wire       tile_needs_second = (tile_max_row >= 7'd32);
wire       data_ready        = tile_needs_second ? run_u1_ready : run_u0_ready;

wire half_free  = ({1'b0, br} < (freed + 4'd2));
wire short_next = (job_K == 5'd2) && (pass_cols <= 4'd3);
wire gap_ok     = (since_end >= (short_next ? GAP_SHORT : GAP_END));
wire can_start  = (run_state == RS_RUN) && data_ready && !issued_all && !start_pass &&
                  (inflight != 2'd2) && !ir_pipe_busy && !kf_col0_busy && half_free && gap_ok;
```
- Note `!start_pass` in `can_start`: prevents back-to-back pulses before `ir_pipe_busy`/`kf_col0_busy` rise 1 cycle after `start_pass`.
- When `start_pass == 1`, `bc` advances by `i_step` (`i_cnt` tiles when aggregated, `1` otherwise), wrapping to `bc <= 0; br <= br + 1` when `bc == nb_m1`, or setting `issued_all <= 1` on the final corner tile.
- `array_clk_en = start_pass || (inflight != 2'd0)` wakes the PE clock gates 1 cycle before the first pass enters and turns them off the exact cycle the last pass finishes writing!

---

## 3. Write Side (`out_wr_*` & `blk_push`, Lines 225–251)

The write side mirrors the issue side's aggregation geometry using `(wbr, wbc)` and counts `pv = 0..15` on every `pix_run = (run_state == RS_RUN) && pix_valid`:
- `pe_row = ~pv[2:0]`: reverses `0..7` → `7..0` to match the array's bottom-to-top drain order.
- `pv[3]`: `0` during cycles `0..7` (cols `0..3` → even word), `1` during cycles `8..15` (cols `4..7` → odd word).
- `w_map = map_lane(pe_row, w_agg_h)` decodes `{w_grp, w_sub}`:
  - `out_wr_en = pix_run && ({1'b0, pe_row} < w_rows)` (suppresses unused PE rows on short bottom tiles!)
  - `out_wr_row = {wbr[0], w_sub}` (ping-pong half `wbr % 2`, row `0..7`)
  - `out_wr_word = {(wbc + w_grp), pv[3]}` (word index `0..15`)
  - `out_wr_byte_en[b] = ({pv[3], b} < w_cols[2:0]) || w_cols[3]` (zero-masks pixels beyond `S`)
  - `blk_push = last_pix && last_wcol`: pushes the completed 8-row block to `output_streamer` on `pv == 15` of the rightmost tile (`wbc == nb_m1`).
- `inflight <= inflight + {1'b0, start_pass} - {1'b0, last_pix}` keeps exact count even if a new pass starts the same cycle an older pass finishes!

---

## 4. Clean `` `ifdef OVERLAPPED `` Separation (Lines 106–161 & 254–440)

| Logic Block | Base (`ifndef OVERLAPPED`) | Overlapped (`ifdef OVERLAPPED`) |
| :--- | :--- | :--- |
| `nxt_ready` | `!nxt_load_active && (nxt_run_state == RS_IDLE)` | Also allows early accept when `!nxt_pend_valid && !accept_to_run && !promote_pend && next_unit_free` |
| `pend_*` registers (~71 FFs) | **Compiled out** (0 FFs) | Latches preloading next job's full config + `pend_u0_ready` / `pend_u1_ready` |
| `load_base_unit` / `load_k_bank` | Tied to `1'b0` / `1'b0` | Dynamic ping-pong (`next_base_unit`, `~pass_k_bank`) |
| `allow_second_unit` | Tied to `1'b1` | `load_for_run ? 1'b1 : pend_second_free` (stalls `input_loader` before row 32 if running job still reads `~pend_base_unit`) |
| `promote_pend` | `1'b0` | On `done && pend_valid`, atomically copies `pend_*` into running job registers with zero bubble, forwarding same-cycle `first_unit_done`/`load_done` pulses |
