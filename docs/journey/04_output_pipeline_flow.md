# Stage 04 — Output Pipeline & Streamer (Flow & Architecture)

## 1. Mission of the Output Subsystem

The systolic array drains **64 finished 24-bit sums per tile pass** in two back-to-back 8-cycle bursts (columns `0..3` for rows `7..0`, then columns `4..7` for rows `7..0`), whereas the external output interface expects **continuous, row-major, 8-bit saturated pixels packed 4 per 32-bit word** under arbitrary `out_ready` backpressure.

Four stages perform this transformation seamlessly:
1. **`mux_director`**: Self-timed 8-to-4 combinational multiplexer driven by column 0's end packet — cuts the number of expensive 24×8 scalers in half (4 lanes instead of 8) with **zero stall cycles**.
2. **`output_stage` (`mux_q` + `scale_q` + `4× scaler` + `4× shifter`)**: Registers the 96-bit drain mux (`mux_q`) and local per-lane `scale_q`, then executes the exact quantization rule $\min(\lfloor (\text{acc}\cdot M + 2^{s-1}) / 2^s \rfloor, 255)$ in a 4-cycle pipeline (`mux_q` → `prod_r` → `s1_scaled` → `pixel`).
3. **`output_sram` (1 KB Ping-Pong Buffer)**: Stores two 8-row halves (`rows 0..7` and `rows 8..15`, 16 words/row). While `output_stage` writes tile row `br` into half `br % 2`, `output_streamer` concurrently reads and streams out tile row `br - 1` from half `(br - 1) % 2`.
4. **`output_streamer`**: Captures returning SRAM words into a dedicated clock-gated `st2_data` register (zero half-cycle muxes), strips invalid row-end padding bytes using a 0..3 byte carry register, and buffers words in a **5-entry credit-based FIFO** so downstream `out_ready` stalls never disturb SRAM reads.

---

## 2. Exact Timing of the 8-to-4 Demux & 3-Cycle Rescaler

Trace the end packet of column 0 exiting the bottom of `systolic_array` (`down_pass[191:168]`):
- Column 0 started with `GATE_SEED = 1` and hopped through 8 rows (`r = 0..7`), incrementing `+1` per row → it exits row 7 carrying `dir_init = 9` (`4'b1001`).
- `mux_director` detects `end_of_kernel` (`tag == 8'hFF && valid && end`) while `director_reg == 0` and loads `director_reg <= 5'b01001` (`9`).
- Counting up 1 per cycle:
  - **`01001..01111` (7 cycles)**: `scaler_en = director_reg[4] = 0` (waits while row 7's sums reach the bottom edge).
  - **`10000..10111` (8 cycles)**: `scaler_en = 1`, `director_reg[3] = 0` → selects **columns 0..3** (`down_pass[191:96]`) for rows `7, 6, 5, 4, 3, 2, 1, 0`!
  - **`11000..11111` (8 cycles)**: `scaler_en = 1`, `director_reg[3] = 1` → selects **columns 4..7** (`down_pass[95:0]`) for rows `7, 6, 5, 4, 3, 2, 1, 0`!
  - Wraps `5'b11111 → 5'b00000` and stops automatically.

### Why 33 Bits Inside `scaler`? (Worked Extreme Case)
Suppose $K = 16$, every pixel and weight is `255`, $M = 255$, $s = 31$ (`tests/mine/e02_s1_s31`):
- $\text{acc} = 256 \times 255^2 = 16{,}646{,}400 = \text{0xFE0100}$.
- $\text{acc} \times M = 16{,}646{,}400 \times 255 = 4{,}244{,}832{,}000 = \text{0xFD02FE00}$ (fits in 32 bits!).
- Rounding bias for $s = 31$: $2^{30} = 1{,}073{,}741{,}824 = \text{0x40000000}$.
- Sum: $\text{0xFD02FE00} + \text{0x40000000} = \mathbf{5{,}318{,}573{,}824 = \text{0x1\_3D02FE00}}$ — **requires 33 bits!**
- Shifting right by `31`: `0x1_3D02FE00 >> 31 = 2`! If the carry-out bit `[32]` were dropped, the result would wrongly be `0`! `kogge_stone_32.cout` preserves bit `[32]` cleanly.

---

## 3. Ping-Pong Output SRAM & Byte Repacking

### Byte Ordering & Padding Mask (`output_sram`)
- `output_stage` outputs 4 lanes `[31:0]` where lane 3 = leftmost column of the 4-pixel group (`4*word + 0`) and lane 0 = rightmost (`4*word + 3`).
- `output_sram` reverses the 4 bytes (`lane 3 → byte 0 ... lane 0 → byte 3`) and ANDs each byte with `out_wr_byte_en[b]` (`column 4*word + b < S`), writing **all 4 bytes** (`wmask = 4'hF`) so stale padding from an earlier block can never leak through.
- Notice `pe_row = ~pv[2:0]` (`7, 6, ..., 0`) because sums drain bottom-to-top! Writing to `{wbr[0], w_sub}` automatically reorders the rows into normal top-to-bottom raster order in `output_sram`.

### Dense Stream Repacking (`output_streamer`)
- For any $S$ not divisible by 4 (e.g., $S = 62$: 15 full words + 1 partial word with 2 valid bytes), row `r` ends mid-word.
- `output_streamer` reads `ceil(S/4)` words per row in raster order (`cur_row = 0..S-1`, `cur_word = 0..w4-1`), captures `rd_data` into `st2_data`, masks out padding bytes (`nd = st2_data & bmask`), concatenates them after its 0..3-byte `carry_data`, and pushes a full 32-bit word into its **5-entry FIFO** whenever `carry_len + st2_vb >= 4`.
- At the end of the job (`st1_last`), if leftover bytes remain (`new_len != 0`), `flush_pend` pushes one final zero-padded word tagged with `last = 1`.
- When that `last = 1` word transfers (`out_valid && out_ready`), `last_sent` pulses for 1 cycle → triggering top-level `done`!
