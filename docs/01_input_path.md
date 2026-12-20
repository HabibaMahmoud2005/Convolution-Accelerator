# conv_accel — Input Path

| | |
| :--- | :--- |
| **Scope** | Input stream → on-chip storage: `input_loader`, `kernel_sram`, `image_sram` |
| **RTL files** | `rtl/input_loader.v`, `rtl/kernel_sram.v`, `rtl/image_sram.v`, `rtl/clk_gate.v` |
| **Builds** | Base and Overlapped (same RTL; bank and unit selection are constants in Base) |
| **Source** | Submitted RTL (`rtl/`, Dec 2026). Memory counts: **Base 3 OpenRAM macros, 4 KB; Overlapped 4 macros, 6 KB** |
| **Related** | `04_feeding_computation.md` (readers of these memories), `03_controller_and_top.md` (load handshakes) |

---

## 1. Purpose

The external stream delivers tightly packed 32-bit words (4 pixels per word, no padding between image rows). The compute side needs every image row to start at a word boundary so that readers can address any row and column with a shift and a concatenation. The input path performs three jobs:

1. Accept the stream through a valid/ready interface (kernel words first, then image words).
2. Store the kernel densely and re-align the image so every row starts at byte 0 of word 0.
3. Report progress (`first_unit_done`, `load_done`) so the controller can start computing before the whole image is loaded.

```
in_data[31:0] ──▶ input_loader ──┬─▶ kernel_sram  (1 KB, 2 banks of 64 words)
 in_valid / in_ready             │
                                 └─▶ image_sram   (Base: 2 KB ring, unit 0 · Overlapped: unit 0 + unit 1, 2 KB each)
```

---

## 2. Stream Format

| Phase | Words | Content |
| :--- | :--- | :--- |
| Kernel | `⌈K² / 4⌉` | Weights in row-major order, 4 per word, first weight in bits `[7:0]` |
| Image | `⌈N² / 4⌉` | Pixels in row-major order, 4 per word; image rows are **not** padded to word boundaries |

The image phase always starts on a fresh word, even if the kernel does not fill its last word. The kernel word count comes from a lookup table (`k_words_m1_lut`) for `K = 2..16`, which avoids a 5×5 multiplier.

---

## 3. `input_loader`

### 3.1 State machine

| State | `in_ready` | Behaviour |
| :--- | :---: | :--- |
| `ST_IDLE` | 0 | Waits for `start_load`. On the accept edge it latches per-job constants (section 3.3) and moves to `ST_KERNEL` |
| `ST_KERNEL` | 1 | Every `in_valid` word is written to `kernel_sram` at `{1'b0, k_bank, word[5:0]}`. After `k_words_m1 + 1` words it moves to `ST_IMAGE` |
| `ST_IMAGE` | `!is_flush && !stall_second` | Row re-alignment (section 3.2). Returns to `ST_IDLE` after the last image word is written |

`start_load` is the controller's accept pulse (`start && ready`), so the loader samples `cfg_image_size` and `cfg_kernel_size` on the same edge in which the job is accepted.

### 3.2 Row re-alignment

A 3-byte `carry_buf` (with `carry_cnt` = 0..3 valid bytes) joins leftover bytes from one input word with the next. Every SRAM write is one full, row-aligned word.

- **Consume cycle**: `comb` = `carry_buf` bytes followed by the 4 `in_data` bytes (up to 7 bytes). The low 4 bytes are written, masked by `bmask`; the rest becomes the new `carry_buf`.
- **Row end**: the last word of a row holds `last_need = ((N−1) mod 4) + 1` valid bytes (1..4). Bytes beyond column `N−1` are written as zero.
- **Flush cycle**: when the carry alone already completes the last word of a row (`carry_cnt ≥ last_need`), the loader writes the carry without consuming input and drops `in_ready` for that one cycle. This costs at most one bubble per image row.
- `carry_cnt` is updated only at row ends (`carry_cnt − need_bytes`, exact modulo 4). Within a row it is constant.

**Worked example, N = 18** (`last_need = 2`, 5 SRAM words per row):

| Row | `carry_cnt` at row start | Input words consumed | Flush? | `carry_cnt` at row end |
| :---: | :---: | :---: | :---: | :---: |
| 0 | 0 | 5 | no | 2 |
| 1 | 2 | 4 | yes (2 carried bytes complete the row) | 0 |
| 2 | 0 | 5 | no | 2 |

So two rows take 9 input words and 10 SRAM writes. When `N mod 4 = 0`, `carry_cnt` is always 0 and there are no bubbles: a 64×64 image loads in 1024 cycles.

### 3.3 Per-job precomputation (timing optimisation)

On the accept edge the loader latches `img_N_m1`, `row_words_m1`, `last_need`, `last_bmask`, `k_words_m1`, `base_unit_q`, `k_bank_q`. The registered flags `row_last_q` (`cur_word == row_words_m1`) and `last_row_q` (`cur_row == img_N_m1`) are also kept as flip-flops. This removes the 7-bit `N − cur_col` subtractor from the paths driving `in_ready` and `img_wr_data` (the 22.7 ns path in the initial baseline).

### 3.4 Write addressing

| Output | Value |
| :--- | :--- |
| `img_wr_unit` | `base_unit_q ^ cur_row[5]` (rows 0..31 → `base_unit`, rows 32..63 → the other unit) |
| `img_wr_addr` | `{cur_row[4:0], cur_word[3:0]}` (16-word slot per row) |
| `k_wr_addr` | `{1'b0, k_bank_q, k_wcnt[5:0]}` |

All write strobes and data are registered outputs.

### 3.5 Handshake signals

| Signal | Direction | Meaning |
| :--- | :---: | :--- |
| `start_load` | in | Accept pulse from controller; job constants are sampled |
| `base_unit`, `k_bank` | in | Physical image unit holding rows 0..31 and kernel bank for this job (constant 0 in Base) |
| `allow_second_unit` | in | **Overlapped:** 1 when rows 32..N−1 may be written; `stall_second = (state == ST_IMAGE) && cur_row[5] && !allow_second_unit` holds `in_ready` low before row 32 is written. **Base:** the port carries the controller's ring write grant `img_allow`, and `stall_second = (state == ST_IMAGE) && !allow_second_unit` holds `in_ready` low before **every** image write that is not granted |
| `rows_written` | out | Image rows `0..rows_written−1` are fully written (`= cur_row`); used by the Base controller for early pass issue and the ring slot check |
| `first_unit_done` | out | 1-cycle pulse when row 31 (or the last row if `N ≤ 32`) is written |
| `load_done` | out | 1-cycle pulse when the last image word is written |
| `kernel_done`, `busy` | out | Present on the module but left unconnected in `conv_accel` |

---

## 4. Memory Subsystem

### 4.1 Macro inventory

| Instance | Macro | Size | Organisation | Role |
| :--- | :--- | :---: | :--- | :--- |
| `u_ksram.u_sram` | `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | 256 × 32 | Kernel (write port 0, read port 1) |
| `u_isram.u_sram0` | `sky130_sram_2kbyte_1rw1r_32x512_8` | 2 KB | 512 × 32 | Base: 32-row image ring (slot `row % 32`) · Overlapped: image rows 0..31 (relative to `base_unit`) |
| `u_isram.u_sram1` | `sky130_sram_2kbyte_1rw1r_32x512_8` | 2 KB | 512 × 32 | **Overlapped only**: image rows 32..63 |
| `u_osram.u_sram` | `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | 256 × 32 | Output ping-pong (see `02_output_path.md`) |

Total: **Base 4 KB (3 macros), Overlapped 6 KB (4 macros)**, both inside the 8 KB budget. No flip-flop bulk buffers are used.

| Macro spec | 2 KB macro | 1 KB macro |
| :--- | :---: | :---: |
| Size (µm) | 683 × 417 | 480 × 398 |
| Area | 0.28 mm² | 0.19 mm² |
| Address width | 9 bits | 8 bits |
| Ports | 1rw1r (port 0 read/write, port 1 read-only) | 1rw1r |
| Byte write mask | `wmask0[3:0]` (tied to `4'hF`) | `wmask0[3:0]` (tied to `4'hF`) |

### 4.2 `image_sram` behaviour

- **Layout**: row `r` of a unit is at `{row[4:0], word[3:0]}`; the caller supplies the unit bit separately (`wr_unit`, `rd0_unit`, `rd1_unit`).
- **Base (ring)**: only unit 0 exists and `image_sram` ignores the unit inputs. Row `r` goes to slot `r % 32`, so the loader may overwrite slot `r % 32` once the pass that needed row `r − 32` no longer reads it; the controller enforces this with `rows_written < 8·br + 32` and `img_allow` (`03_controller_and_top.md`, section 3.4). The loader exposes `rows_written` for early pass issue.
- **Write**: uses port 0 of the selected macro.
- **Read A** (`rd0_*`): uses port 0 of the selected macro. It is dropped only if a write targets the **same** macro in that cycle (`rd0_u0 = !wr_u0 && rd0_en && !rd0_unit`); the other macro can be read concurrently.
- **Read B** (`rd1_*`): uses port 1, read-only, never blocked by a write.
- **Read data** is valid only in the cycle after the request. `rd0_unit_q` / `rd1_unit_q` (reset flops) remember which macro answered and select `rd0_data` / `rd1_data`. Reads may alternate units every cycle on both ports.
- **Clock gating**: four ICGs (two per macro) enable port clocks only in cycles in which that port is used.

### 4.3 `kernel_sram` behaviour

- 256 words; the kernel needs addresses `0..63` (Bank 0). Bank 1 (`64..127`) is used only in the Overlapped build.
- Port 0 writes only; port 1 reads only; `rd_data` is `dout1` directly with no output register and no reset.
- Two ICGs gate the write and read port clocks.

### 4.4 Read and write timing contract

- A request is latched at the rising edge that ends cycle `t`. Read data is valid **only during cycle `t + 1`**; the PDK model turns `dout` to X after the following edge, so the consumer must capture at the edge that ends cycle `t + 1`.
- A write is visible to a read issued in the very next cycle.
- Reads can be issued every cycle.

### 4.5 Library fix

Local copies of the two macro `.lib` files are kept in `config/lib/`, with `max_transition` on `addr0`, `addr1` and `wmask0` raised from `0.04` to `0.5` ns to avoid LibreLane `RSZ-0090`. Both flow configurations point at these copies. Side effect: the timing tables stop at 0.04 ns, so slower edges are extrapolated by the timing engine.

---

## 5. Design Decisions

| Decision | Reason |
| :--- | :--- |
| Word-aligned rows with a 16-word stride | Address is just `{row[4:0], word[3:0]}`: no multiplier or adder. Makes the two-port, arbiter-free read schedule possible (`04_feeding_computation.md`) |
| One 2 KB image macro as a 32-row ring (Base) | A tile pass needs at most `8 + 16 − 1 = 23` rows, so 32 slots suffice; dropping the second macro saves 0.2845 mm². Compute starts as soon as the first rows are written (`rows_written`) |
| Two 2 KB image macros (Overlapped only) | Unit ping-pong: the next job preloads into the macro the running job has released (`06_bonus_overlapped_edits.md`) |
| Flush cycle instead of a wider datapath | A single 3-byte carry register handles any `N`; the cost is at most one stall cycle per row |
| Constants latched at accept | Removes arithmetic from `in_ready` and write-data paths |
| Registered write outputs | SRAM pins are driven directly by flip-flops |

---

## 6. Verification

| Testbench | Coverage | Result |
| :--- | :--- | :---: |
| `tb_input_loader` | Loader unit test: kernel and image write sequences into the SRAM wrappers | PASS |
| `tb_input_srams` | 7 steps: kernel read-back and byte mask, 64-row image write across both units, same-cycle dual-port reads (cross-unit, same-unit, unit switch), max address `9'h1FF`, 16 back-to-back reads on both ports, port B read while port 0 writes the other unit, image byte mask | PASS |
| Full-chip regression | `b03_all_sizes` covers every output size `S = 1..63`, `e07_n_mod4` covers `N mod 4 ≠ 0`, `s02_in_stall` and `s03_both` cover input stalls | 147/147 RTL and GLS |