# conv_accel — Feeding the Computation

| | |
| :--- | :--- |
| **Scope** | Turning stored data into the two skewed streams the array needs: `image_reader`, `row_feeder`, `kernel_feeder`, `kernel_gate` |
| **RTL files** | `rtl/image_reader.v`, `rtl/row_feeder.v`, `rtl/kernel_feeder.v`, `rtl/kernel_gate.v` |
| **Builds** | Base and Overlapped (identical RTL) |
| **Source** | Submitted RTL (`rtl/`, Dec 2026) |
| **Related** | `01_input_path.md` (memories read here), `05_compute_core.md` (consumer), `03_controller_and_top.md` (`start_pass`) |

---

## 1. Purpose

`PE(r, c)` computes output `out[R0 + r][C0 + c]`. In an output-stationary array this requires, at every PE, the weight `W[i][j]` and the pixel `I[R0 + r + i][C0 + c + j]` to arrive in the **same cycle**. The feeders create that alignment:

- **Pixels** enter at the left edge, one lane per PE row, skewed by 1 cycle per row.
- **Weights** enter at the top edge, one packet stream per PE column, skewed by 2 cycles per column.

```
                kernel_sram ─▶ kernel_feeder (8 × kernel_gate) ─▶ w_in[191:0]  (top of array)
 start_pass ─▶
                image_sram  ─▶ image_reader ─▶ row_feeder ────────▶ x_in[63:0]   (left of array)
```

`start_pass` (from the controller) reaches both feeders in the same cycle `s`. Everything below is relative to `s`.

---

## 2. Pass Geometry

For a tile with `sr` rows, `sc` columns and kernel size `K`:

| Quantity | Formula | Range |
| :--- | :--- | :--- |
| Pixels needed per input row | `Lr = sc + K − 1` | 2..23 |
| Streamed length per row | `L = ⌈Lr / 4⌉ × 4` | 4..24 |
| Idle cycles after each kernel row | `pass_gap = L − K` | 0..10 |
| Pass length | `K × L` cycles of lane-0 activity | |

Padding `L` to a multiple of 4 makes every kernel row start on an image-word boundary. Tile column origins `C0 = 8·bc` are multiples of 4, so every read starts at a word boundary too.

---

## 3. `image_reader`

### 3.1 Single lane-0 counter plus a delay line

Only lane 0 has counters: `i_cnt` (kernel row, 0..K−1) and `q_cnt` (position in the row, 0..L−1). Decoded signals are delayed through shift chains so lane `r` runs the identical sequence `r` cycles later:

| Signal | Meaning |
| :--- | :--- |
| `act0` | `run && q < Lr`: this pixel is real and must be shifted out |
| `rdw0` | `act0 && q mod 4 == 0`: a new word is needed |
| `act_d`, `pid_d`, `rdw_d`, `i_d`, `qw_d` | Delayed copies (`act`/`pid` up to 9 stages, `rdw`/`i`/`q/4` up to 7) |

Lane `r` reads at stage `r` and shifts at stage `r + 2`. A `pass_id` bit toggles per pass and tags the shift stages, with `rows_prev` holding the previous pass's `sr`, so the tail of one pass can overlap the start of the next.

### 3.2 Zero-arbiter dual-port schedule

Lane `r` requests a word only when `(t − r) mod 4 == 0`. Lanes 0..3 have distinct residues mod 4, so at most one of them needs a word in any cycle; the same holds for lanes 4..7. Therefore:

| Port | Serves | Registered outputs |
| :--- | :--- | :--- |
| Port A (`rd0_*`) | lanes 0..3 | `rd0_en`, `rd0_unit`, `rd0_addr`, `ld0_en`, `ld0_row` |
| Port B (`rd1_*`) | lanes 4..7 | `rd1_en`, `rd1_unit`, `rd1_addr`, `ld1_en`, `ld1_row` |

No arbiter and no stall input exist. An OR-style select suffices. A new pass can start as soon as `pipe_busy` (`run || |rdw_d[6:1]`) is low.

### 3.3 Address generation

| Field | Formula |
| :--- | :--- |
| Image row | `R0 + sub_row + i` (≤ 63) |
| Word in row | `C0/4 + 2·grp + q/4` (≤ 15) |
| Physical unit | `base_unit_q ^ row[5]` (Overlapped). In Base there is one macro: `image_sram` ignores the unit bit (`base_unit` is constant 0) and the slot is `row % 32` (address `{row[4:0], word}`) |
| SRAM address | `{row[4:0], word[3:0]}` |

`grp` and `sub_row` come from `map_lane(lane, agg_h)`. For a normal pass (`agg_h = 0`), `grp = 0` and `sub_row = lane`. For a bottom-row aggregated pass (`agg_h = 1..4`) the 8 PE rows are split into horizontal groups of `agg_h` rows; each group is a full 8-column tile shifted by 2 words, so alignment and the port A/B invariant still hold. Lanes `≥ sr` stay idle.

### 3.4 Timing contract (`s` = cycle of `start_pass`, pixel index `n = i·L + q`)

| Event for lane `r` | Cycle |
| :--- | :--- |
| SRAM read request | `s + 2 + n + r` |
| `row_feeder` load (`ld_en`, data valid) | `s + 3 + n + r` |
| Pixel `n` on `x_in[r]` (enters `PE(r, 0)`) | `s + 4 + n + r` |

---

## 4. `row_feeder`

Eight lanes, each a 32-bit shift register (`lane_reg`) with its own ICG:

| Operation | Priority | Action |
| :--- | :---: | :--- |
| Load from port A (`ld0_en` and `ld0_row == lane`) | 1 | `lane_reg <= ld0_data` |
| Load from port B | 2 | `lane_reg <= ld1_data` |
| Shift (`shift_en[lane]`) | 3 | `lane_reg <= {8'd0, lane_reg[31:8]}` |

`x_out[8r +: 8] = lane_reg[7:0]`: the lane emits one pixel per shift, least significant byte first. The lane clock is enabled only when a load or shift happens, so idle and unused lanes do not toggle (256 flip-flops in total). The `ld*_skip` inputs support dropping leading bytes but are tied to 0 in tile mode, because `C0` is always a multiple of 4.

---

## 5. `kernel_feeder` and `kernel_gate`

### 5.1 Packet format on the 24-bit vertical bus

| Bits | Field | Notes |
| :--- | :--- | :--- |
| `[23:16]` | `8'hFF` tag | Unambiguous: a valid sum is at most `0xFE0100` |
| `[15]` | `valid` | 1 = weight packet |
| `[14]` | `end` | 1 on the last weight of the pass |
| `[13:10]` | `dir_init` | Drain seed of the column (`GATE_SEED`) |
| `[9:8]` | spare | 0 |
| `[7:0]` | weight | |

Idle cycles (kernel-row gaps and inactive columns) carry `24'hFF0000`.

### 5.2 `kernel_gate` (one per column)

| Item | Detail |
| :--- | :--- |
| Seed | `GATE_SEED = 1, 3, 5, 7, 1, 3, 5, 7` for columns 0..7 |
| Counters | `elem_cnt` (weights left in the row), `gap_cnt` (idle cycles left), `row_cnt` (rows left), `active`, `in_gap` |
| `req_pop` | Registered (`req_q <= pop_next`): equals `active && !in_gap` but taken straight from a flop, removing the AND gate and the fan-out tree into PE row 0 |
| `is_last` | `row_cnt == 0 && elem_cnt == 0`: sets the `end` bit |
| `pop_next` | Combinational look-ahead of next cycle's `req_pop`; no stall support (Option B) |

### 5.3 `kernel_feeder`

| Function | Mechanism |
| :--- | :--- |
| SRAM read | Fully registered interface (`k_rd_en`, `k_rd_addr`). Word 0 is requested in cycle `s + 1`. Further words are prefetched into `kbuf` (one-word buffer) whenever `kbuf` is empty or being consumed and no read is in flight |
| Column 0 source | `kreg0` (32 bits, 4 weights); `gate_pop[0]` shifts it; the next word is taken from `kbuf` (or bypassed from the SRAM return) when the last byte pops |
| Column skew | Columns 1..7 take weight and start pulse through 2 register stages per column (`w_pipe0/1`, `st_pipe0/1`), so column `c` is `2c` cycles after column 0. The chain always advances, so the next `start_pass` may overlap the last 2 cycles of columns 6..7 |
| Active columns | `col_start = st_pipe1[c] && (c < latched_cols)`: columns beyond the tile width stay closed |
| Kernel bank | `k_rd_addr = {1'b0, bank, word[5:0]}`; `bank = pass_k_bank` (0 in Base) |
| Word count | `k_total_words = ⌈K²/4⌉` from a lookup table |
| Status | `busy` (any activity), `col0_busy` (column 0 still active; a new pass may start when 0) |
| Clock gating | One ICG (`u_kf_cg`, enable `start_pass || busy`) gates the feeder and all 8 gates (about 347 flip-flops) when idle |

### 5.4 Timing contract (weight side)

| Event | Cycle |
| :--- | :--- |
| Registered read of word 0 | `s + 1` |
| Word arrives in `kreg0` | `s + 2` |
| `start_col0_reg` | `s + 3` |
| Weight 0 leaves column-0 gate | `s + 4` |
| Weight `n` enters `PE(0, c)` | `s + 4 + n + 2c` |

---

## 6. Alignment Proof

Weight `n` (kernel row `i`, column `j`) travels down column `c` and reaches `PE(r, c)` at

`s + 4 + n + r + 2c`.

`PE(r, c)` needs pixel index `n + c` from lane `r` (same input row, `c` columns to the right). That pixel leaves `x_in[r]` at `s + 4 + (n + c) + r` and moves `c` hops to the right, reaching `PE(r, c)` at

`s + 4 + (n + c) + r + c = s + 4 + n + r + 2c`.

The two arrivals coincide for every `(r, c, n)` and every `K` in 2..16. Because the pixel stream has `Lr ≤ L` real pixels per row and the gate inserts `L − K` idle cycles after each kernel row, `n` advances identically on both sides.

**Worked example** (`K = 3`, `sc = 8`, `start_pass` at cycle 10): `Lr = 10`, `L = 12`, `pass_gap = 9`.

| Cycle | Image side, lane 0 | Kernel side, column 0 |
| :---: | :--- | :--- |
| 10 | `start_pass`: latch `R0, C0, sr, sc, K, Lr, L` | `start_pass`: latch `K, gap = 9, cols`; request word 0 |
| 11 | `run = 1`; `rdw0`; `rd0_en` registered | SRAM read of word 0 |
| 12 | SRAM reads row `R0`, word `C0/4` | `k_rd_data` into `kreg0`; `start_col0_reg` armed |
| 13 | `row_feeder` loads 4 pixels (`ld0_en`) | `kernel_gate[0]` sees `start_col` |
| **14** | **`x_in[0]` = pixel 0 enters `PE(0,0)`** | **`w_in[0]` = weight 0 enters `PE(0,0)`** |

---

## 7. Design Decisions

| Decision | Reason |
| :--- | :--- |
| Word-aligned rows and `L` padded to a multiple of 4 | Zero-conflict port assignment, no arbiter |
| Lane-0 counters plus delay line | One counter set instead of eight; no per-lane division |
| Registered SRAM control pins everywhere | Removed the 19.2 ns kernel-gate-to-SRAM path of the baseline |
| One-word prefetch buffer (`kbuf`) | Hides the 1-cycle registered-read latency |
| Registered `req_q` in `kernel_gate` | Cuts the critical path into PE row 0 |
| Depth-1 ICGs on lanes and on the feeder | Idle lanes and idle kernel logic draw no clock power |

---

## 8. Verification

| Testbench | Result |
| :--- | :--- |
| `tb_image_reader` | PASS (15.5 s) |
| `tb_feeders` | PASS |
| `tb_input_to_array` | PASS (loader → SRAM → feeders → array, 7.5 s) |
| Full-chip regression | 147/147 RTL and GLS; `e08_short_passes` covers the shortest passes, `b03_all_sizes` all aggregation heights |