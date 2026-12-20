# conv_accel — Output Path

| | |
| :--- | :--- |
| **Scope** | Systolic array drain → output stream: `mux_director`, `output_stage` (`scaler` ×4, `shifter` ×4), `output_sram`, `output_streamer` |
| **RTL files** | `rtl/mux_director.v`, `rtl/output_stage.v`, `rtl/scaler.v`, `rtl/shifter.v`, `rtl/output_sram.v`, `rtl/output_streamer.v` (arithmetic from `rtl/fast_arith.v`) |
| **Builds** | Base and Overlapped (identical RTL) |
| **Source** | RTL snapshot `rtl.zip` (Dec 2026) |
| **Related** | `05_compute_core.md` (drain schedule), `03_controller_and_top.md` (write-side addressing) |

---

## 1. Purpose

The array drains 64 finished 24-bit sums per tile pass as two back-to-back bursts of 8 cycles: columns 0..3 for rows 7..0, then columns 4..7 for rows 7..0. The external interface wants continuous, row-major, 8-bit pixels packed four per 32-bit word, under arbitrary `out_ready` back-pressure. The output path converts one into the other in four steps:

```
systolic_array.bus_out ──▶ mux_director ──▶ output_stage ──▶ output_sram ──▶ output_streamer ──▶ out_data
 (8 × 24-bit columns)      8→4 select      scale+shift       ping-pong         repack + FIFO
```

Quantisation rule implemented (exact halves round up, `s = 0` uses no bias):

`y = min( ⌊ (acc × M + bias) / 2^s ⌋ , 255 )`, with `bias = 0` if `s = 0`, otherwise `2^(s−1)`

---

## 2. `mux_director` — 8-to-4 column selection

Only 4 scaler lanes exist instead of 8, halving the number of 24×8 multipliers, with zero stall cycles because the two column groups arrive in separate 8-cycle bursts.

| Item | Detail |
| :--- | :--- |
| Trigger | `end_of_kernel` = column 0's packet on `down_pass[191:168]` has tag `8'hFF`, `valid = 1`, `end = 1`, while `director_reg == 0` |
| Load value | `{1'b0, down_pass[181:178]}`. Column 0 starts with seed 1 and gains +1 per row hop, so it leaves row 7 with `dir_init = 9` (`5'b01001`) |
| Count | +1 per cycle, wraps `5'b11111 → 5'b00000` and stops |
| `scaler_en` | `director_reg[4]` |
| Column select | `director_reg[3]`: 0 selects `down_pass[191:96]` (columns 0..3), 1 selects `down_pass[95:0]` (columns 4..7) |

| `director_reg` | Cycles | `scaler_en` | Select | Content |
| :--- | :---: | :---: | :---: | :--- |
| `01001 … 01111` | 7 | 0 | – | Waiting for row 7's sums to reach the bottom edge |
| `10000 … 10111` | 8 | 1 | cols 0..3 | rows 7, 6, …, 0 |
| `11000 … 11111` | 8 | 1 | cols 4..7 | rows 7, 6, …, 0 |

The top level reverses column order (`down_pass[24*(7−c) +: 24] = bus_out[24*c +: 24]`) so column 0 sits in `[191:168]`. Lane `k` of `mux_out` therefore holds the column `3 − k` of the selected group: lane 3 is the leftmost pixel, lane 0 the rightmost.

---

## 3. `output_stage` — registered mux, 4× scaler, 4× shifter

### 3.1 Pipeline

| Stage | Register | Gated by | Operation |
| :---: | :--- | :--- | :--- |
| 1 | `mux_q` (96 b), `scaler_en_q`, per-lane `scale_q` (8 b) | `mux_clk` (`scaler_en`) | Capture the selected 4 × 24-bit sums |
| 2 | `prod_r` (32 b per lane) | `u_s1_cg` (`en = scaler_en_q`) | `acc × M` with `dadda_mul_24x8` |
| 3 | `s1_scaled` (33 b per lane) | `u_s2_cg` (`en_s1`) | `prod_r + bias` with the 32-bit prefix adder, carry-out kept |
| 4 | `pixel` (8 b per lane), `pix_valid` | `sh_clk` (`en = shifter_en`) | `scaled >> s`, saturate to 255 if any bit `[32:8]` is set |

Latency from `down_pass` to `pixel` is 4 cycles. The controller does not count latency; it counts cycles in which `pix_valid` is high (all four lanes are identical, lane 0 is used).

### 3.2 Why each register exists

| Element | Purpose |
| :--- | :--- |
| `mux_q` | Splits the path `director_reg[3]` → 96-bit mux → 24×8 multiplier (11.1 ns at typical, the worst full-cycle path after the scaler was pipelined) |
| per-lane `scale_q` | Local copy of `M` on the already-gated `mux_clk`: breaks the high-fanout `job_M` → four multipliers path with no extra cycles and no idle power |
| 2-stage scaler | Multiply and add in separate cycles; the rounding constant comes precomputed from the controller (`job_bias`), removing the shifter-derived constant from the loop (23.1 ns path in the initial baseline) |
| No operand isolation | Isolation AND gates were tried and made timing worse (13.6 ns path); the clock-gated registers already hide unused results |

### 3.3 Why the scaler is 33 bits wide

Extreme case: `K = 16`, all pixels and weights 255, `M = 255`, `s = 31`:

| Quantity | Value |
| :--- | :--- |
| `acc` | `256 × 255² = 16,646,400 = 0xFE0100` |
| `acc × M` | `0xFD02FE00` (fits 32 bits) |
| bias for `s = 31` | `2^30 = 0x40000000` |
| sum | `0x1_3D02FE00` — **33 bits** |
| `sum >> 31` | `2` (saturates to 255 together with the upper-bit check) |

Dropping carry-out bit `[32]` would produce a wrong small result, so the adder's `cout` is stored in `s1_scaled[32]`. Test `e02_s1_s31` covers this case.

---

## 4. `output_sram` — ping-pong block buffer

| Item | Detail |
| :--- | :--- |
| Macro | 1 × `sky130_sram_1kbyte_1rw1r_32x256_8` (256 × 32) |
| Layout | 16 rows × 16 words × 4 pixels; address `{row[3:0], word[3:0]}`, `row = output row mod 16`, `word = first column / 4` |
| Halves | Rows 0..7 = half 0, rows 8..15 = half 1. Block row `br` uses half `br mod 2` |
| Write port | Port 0, write only, full word every time (`wmask = 4'hF`) |
| Read port | Port 1, read only; `rd_data` valid in the cycle after `rd_en`; `rd_vld` marks that cycle |
| Clock gating | One ICG per port, enabled by `wr_en` / `rd_en` |

**Byte order and padding.** `output_stage` delivers lane 3 = leftmost column of the 4-pixel group, lane 0 = rightmost. The wrapper reverses the bytes (lane 3 → byte 0 … lane 0 → byte 3) and ANDs each byte with `wr_byte_en[b]` (column `4·word + b < S`). Padding bytes are stored as zero, and because the whole word is always written, stale data from an earlier block can never leak out.

**Row order.** The array drains bottom row first. The controller maps drain cycle `pv` to PE row `~pv[2:0]` (7, 6, …, 0) and writes to `{wbr[0], sub_row}`, so rows land in normal top-to-bottom raster order.

The wrapper does not check half ownership. The controller releases a half only after `output_streamer` has read it (`br < freed + 2`), and the full-design protocol monitor (`tb_top_monitor`) verifies this.

---

## 5. `output_streamer` — repack, back-pressure, done

### 5.1 Pipeline

```
issue ─▶ st0: rd_en/rd_row/rd_word (registered)
         st1: SRAM returns rd_data
         st2: st2_data (clock-gated capture, no mux on the half-cycle SRAM path)
         merge with 0..3 byte carry ─▶ 5-entry FIFO (33 b: data + last) ─▶ out_data / out_valid
```

### 5.2 Behaviour

| Function | Mechanism |
| :--- | :--- |
| Block tracking | `pend` counts blocks pushed (`blk_push`) minus blocks fully issued; reading starts when `pend != 0` |
| Read order | Raster order: `cur_row = 0..S−1`, `cur_word = 0..w4−1` with `w4 = ⌈S/4⌉` |
| Valid bytes | Last word of a row has `vb_last = ((S−1) mod 4) + 1` bytes; others have 4 |
| Merge | `nd = st2_data & bmask`; `total = carry_len + st2_vb`; a full word is pushed when `total ≥ 4`; the remainder (`total mod 4`) stays in `carry_data` |
| Final flush | If the job ends with bytes left, `flush_pend` pushes one zero-padded word tagged `last = 1` |
| Back-pressure | `credit` = FIFO count + in-flight stages (`st2_v`, `st1_v`, `rd_en`) ≤ 4 before a new read is issued, so SRAM reads are never lost when `out_ready` stalls |
| `blk_done` | Pulses one cycle after the last word of a block is read; the controller uses it to free that output half (`freed + 1`) |
| `last_sent` | Registered pulse when the `last` word transfers (`out_valid && out_ready`); the top level turns it into the 1-cycle `done` |
| Output | `out_data = out_valid ? head[31:0] : 0`; 1 word per cycle sustained |

The 5-entry depth is the minimum that sustains one word per cycle with three in-flight pipeline stages.

---

## 6. Design Decisions

| Decision | Reason |
| :--- | :--- |
| 4 scaler lanes, not 8 | Halves multiplier area; the 8-cycle burst structure of the drain makes a 2:1 time-multiplex free |
| Self-timed `mux_director` | No global drain control; it triggers from column 0's end packet |
| Pixel write per 4-pixel word, byte-enabled | Edge tiles (`sc < 8`) need no special case beyond `wr_byte_en` |
| Ping-pong halves | Streamer reads block `br−1` while block `br` is being written |
| Registered SRAM pins on the read side | Removes combinational logic on the half-cycle `dout1` path (the limit for `CLOCK_PERIOD` near 9.5 ns) |

---

## 7. Verification

| Testbench | Result |
| :--- | :--- |
| `tb_scaler` | 3200 results checked, 0 errors |
| `tb_output_stage` | 605 checks, 0 errors |
| `tb_output_sram` | 547 checks, 0 errors: random read-back, all 16 byte-enable patterns, overwrite, simultaneous half write and read, `rd_vld` timing |
| `tb_output_streamer` | 18,456 words checked, 0 errors |
| Full-chip regression | 147/147 RTL and 147/147 GLS; `s01_out_stall` and `s03_both` apply heavy `out_ready` stalls; `e02_s1_s31` exercises the 33-bit case |
