# Stage 02 — Input Subsystem (Code Walkthrough)

**Files covered**: `rtl/input_loader.v`, `rtl/kernel_sram.v`, `rtl/image_sram.v`, `rtl/image_reader.v`, `rtl/row_feeder.v`, `rtl/kernel_gate.v`, `rtl/kernel_feeder.v`

---

## 1. `rtl/input_loader.v` — Streaming Unpacker & Row Aligner

### FSM & Precomputed Constants (Critical-Path Fix O6)
- **3 States**: `ST_IDLE (0)` → `ST_KERNEL (1)` → `ST_IMAGE (2)` → `ST_IDLE`.
- On `start_load`, precomputes once per job (avoiding a runtime 7-bit `N - cur_col` subtractor on `in_ready`):
  - `img_N_m1 = cfg_image_size - 1`, `row_words_m1 = cfg_n_m1[5:2]` ($\lceil N/4 \rceil - 1$).
  - `last_need = cfg_n_m1[1:0] + 1` (valid bytes in the last word of every row, `1..4`), plus decoded 4-bit `last_bmask`.
  - `k_words_m1 = k_words_m1_lut(cfg_kernel_size)` (15-entry LUT for $\lceil K^2/4 \rceil - 1$, zero multipliers).
  - Registered flags `row_last_q` (`cur_word == row_words_m1`) and `last_row_q` (`cur_row == img_N_m1`).

### Carry-Buffer Mechanics
- `carry_buf[23:0]` holds `carry_cnt` (`0..3`) leftover pixels from the previous input word (oldest byte in `[7:0]`).
- `is_flush = row_last_q && ({1'b0, carry_cnt} >= last_need)`: when leftover carry bytes alone can finish the current row, `in_ready` drops for 1 cycle and `flush_word` writes those bytes (zero-padded) without consuming `in_data`.
- Otherwise, `comb[55:0]` concatenates `{in_data, carry_buf}` shifted by `carry_cnt`, emits `cons_word` (masked by `bmask`), and shifts the remaining bytes into `carry_buf`.
- **Early Phase 3 & Overlapped hooks**:
  - `first_unit_done` pulses when row `31` finishes (or on `img_last` if $N \le 32$).
  - `stall_second = (state == ST_IMAGE) && cur_row[5] && !allow_second_unit` cleanly pauses `in_ready` before row `32` if a preloading job must wait for the second image macro.

---

## 2. SRAM Wrappers (`rtl/kernel_sram.v`, `rtl/image_sram.v`)

- **`kernel_sram.v`**: Wraps 1× `sky130_sram_1kbyte_1rw1r_32x256_8`. Port 0 is write-only (`web0 = 0`, `csb0 = ~wr_en`, clock gated by `u_cg0` on `wr_en`); Port 1 is read-only (`csb1 = ~rd_en`, clock gated by `u_cg1` on `rd_en`).
- **`image_sram.v`**: Wraps 2× `sky130_sram_2kbyte_1rw1r_32x512_8` (`u_sram0`, `u_sram1`).
  - **Concurrent R/W across macros (key for Early Phase 3 & Overlapped)**:
    ```verilog
    wire wr_u0  = wr_en && !wr_unit;
    wire wr_u1  = wr_en &&  wr_unit;
    wire rd0_u0 = !wr_u0 && rd0_en && !rd0_unit; // Only blocked if writing SAME macro!
    wire rd0_u1 = !wr_u1 && rd0_en &&  rd0_unit;
    ```
  - Registered `rd0_unit_q` / `rd1_unit_q` select the returning 1-cycle-delayed macro output onto `rd0_data` / `rd1_data`.
  - Four depth-1 `clk_gate` ICGs (`u_u0_cg0/1`, `u_u1_cg0/1`) mute clocks on every idle macro port.

---

## 3. `rtl/image_reader.v` & `rtl/row_feeder.v`

### `image_reader.v` — Single Counter + Delay Line
- Runs **one** lane-0 counter (`run`, `i_cnt` $\in [0, K-1]$, `q_cnt` $\in [0, L-1]$) and derives:
  - `act0 = run && (q_cnt < lr_q)` (pixel is real, not padding)
  - `rdw0 = act0 && (q_cnt[1:0] == 2'b00)` (word boundary)
- Shifts these down compact delay lines (`act_d[9:1]`, `pid_d[9:1]`, `rdw_d[7:1]`, `i_d[27:0]`, `qw_d[20:0]`):
  - **Port A** (`r = 0..3`) and **Port B** (`r = 4..7`) inspect `rdw_w[r] && (r < rows_q)`, apply `map_lane(lane, agg_h_q)`, and register `rd0_*`/`rd1_*` straight into `image_sram`.
  - **Overlapped pass tail safety**: `pass_id` toggles on every `start_pass` and travels in `pid_d`; `shift_nx[r]` picks `rows_q` vs. `rows_prev` based on `pid_w[r+2] == pass_id` so the previous pass's lanes `6..7` finish shifting cleanly while the new pass already starts on lane `0`!
  - `pipe_busy = run || (|rdw_d[6:1])` signals `controller` early while `busy` tracks the entire tail (for safe unit-release tracking).

### `row_feeder.v` — 8 Clock-Gated Shift Lanes
- Generates 8 independent 32-bit `lane_reg` registers, each with its own depth-1 ICG `u_lane_cg` enabled on `hit0 || hit1 || shift_en[g]`.
- Load (`hit0` or `hit1`) beats shift; otherwise shifts right by 8 bits (`{8'd0, lane_reg[31:8]}`), continuously exposing byte 0 on `x_out[8*g +: 8]`.

---

## 4. `rtl/kernel_feeder.v` & `rtl/kernel_gate.v`

### `kernel_feeder.v` — 1-Word Prefetch + 2-Cycle Skew Chain
- **100% Registered SRAM Reads (O7)**: Uses a 1-word prefetch buffer (`kbuf`, `kbuf_v`) ahead of `kreg0`. Whenever `want_refill` is true (`!kbuf_v || pop_last_byte` and no read in flight), it registers `k_rd_en <= 1` and `k_rd_addr <= {1'b0, k_bank_q, k_word_cnt[5:0]}`. Includes direct bypass if `k_rd_data` arrives the exact cycle `kreg0` empties.
- **Unconditional Skew Chain**: `st_pipe0/1[7:1]` and `w_pipe0/1[1:7]` shift every cycle so a new pass can enter column 0 while columns `6..7` finish the previous pass (`col0_busy = run_active || start_col0_reg || gate_active[0]`).
- **Module-level ICG (`u_kf_cg`)**: Gates `kernel_feeder` + all 8 `kernel_gate` modules (~347 FFs) on `start_pass || busy`.

### `kernel_gate.v` — 24-Bit Packetizer
- Parameterized with `GATE_SEED` (`1, 3, 5, 7, 1, 3, 5, 7` for cols `0..7`).
- Counts `elem_cnt` ($K-1 \to 0$), inserts `gap_cnt` ($L-K-1 \to 0$) idle cycles after each kernel row, and repeats for `row_cnt` ($K-1 \to 0$).
- Sets `is_last = active && !in_gap && (row_cnt == 0) && (elem_cnt == 0)`.
- Drives `w_pkt = req_pop ? {8'hFF, 1'b1, is_last, GATE_SEED, 2'b00, w_byte} : 24'hFF0000`.
