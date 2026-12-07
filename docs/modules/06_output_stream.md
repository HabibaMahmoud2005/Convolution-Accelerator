# 06 — Output Memory & Stream (`rtl/output_sram.v`, `rtl/output_streamer.v`)

- **Role**: `output_sram` keeps the finished 4-pixel words of `output_stage` until they can be sent. `output_streamer` reads them back in raster order, removes the row padding, repacks the pixels into dense 32-bit words and sends them on the external output stream (`out_data`, `out_valid`, `out_ready`).
- **Status**: RTL implemented. Testbenches `tb/tb_output_sram.v` and `tb/tb_output_streamer.v` are still planned (see the last section).
- **Files**: `rtl/output_sram.v`, `rtl/output_streamer.v` (uses the PDK macro `sky130_sram_1kbyte_1rw1r_32x256_8`)

## Naming used in the code

| Term | Meaning in this part |
|------|----------------------|
| **Raster order** | Row-major order: output row 0 left to right, then row 1, and so on. The stream is in raster order, and so is the read address sequence of the streamer. |
| **Row, word** | An output row has `S = N-K+1` pixels. They are stored in `ceil(S/4)` memory words (`word` = output column / 4). |
| **Block** | 8 output rows (the last block of a job may have fewer). One block is the unit of `blk_push` and `blk_done`. |
| **Half** | One of the two 8-row halves of the memory: rows 0..7 are half 0, rows 8..15 are half 1. Block `b` uses half `b % 2` (ping-pong). |
| **Producer / consumer** | The producer of a half is the write side (`output_stage` through the controller). The consumer is the streamer. The two sides are decoupled by `blk_push` (producer says "block finished") and `blk_done` (consumer says "half is free again"). |
| **Padding byte** | A byte of a memory word that is not a real pixel (columns beyond `S` in the last word of a row). It is stored as 0 and removed by the streamer. |
| **Carry** | The 0..3 bytes the streamer keeps from the previous memory word until it has 4 bytes for a full output word. |
| **Valid / ready** | The output stream uses an AXI-Stream-style handshake: a word is transferred in a cycle where `out_valid && out_ready`. There is no `last` signal on the stream; the end is reported by `last_sent`. |
| **Credit** | The rule the streamer uses to request an SRAM read only when the output FIFO is sure to have room for its word. |
| **Flush** | Sending the carry bytes of the last word, zero-padded, at the end of a job. |

## Data Path

```
output_stage --> (controller: row/word/byte_en) --> output_sram --> output_streamer --> out_data / out_valid / out_ready
 pixels, pix_valid     wr_en, wr_row, wr_word          1 KB macro      read + merge + 3-word FIFO
                                  blk_push ----------------------------> blk_done, last_sent, busy
```

---

## Output SRAM (`rtl/output_sram.v`)

### Ports

| Port | Dir. | Width | Meaning |
|------|------|-------|---------|
| `clk` | in | 1 | Clock, rising edge |
| `rst_n` | in | 1 | Asynchronous, active-low reset (only clears `rd_vld`) |
| `wr_en` | in | 1 | Write one word this cycle |
| `wr_row` | in | 4 | Output row `% 16` |
| `wr_word` | in | 4 | Output column `/ 4` |
| `wr_pixels` | in | 32 | `output_stage` word: lane `k` = `wr_pixels[8*k +: 8]` |
| `wr_byte_en` | in | 4 | Bit `b` = 1 when memory byte `b` (column `4*word + b`) is a real pixel |
| `rd_en` | in | 1 | Read one word this cycle |
| `rd_row` | in | 4 | Output row `% 16` |
| `rd_word` | in | 4 | Word of the row |
| `rd_data` | out | 32 | Memory word, first pixel in bits `[7:0]` |
| `rd_vld` | out | 1 | `rd_data` is valid in this cycle (1 cycle after `rd_en`) |

### Memory Layout
- One `sky130_sram_1kbyte_1rw1r_32x256_8` macro: 256 words of 32 bits. Address = `{row[3:0], word[3:0]}`, so 16 rows × 16 words × 4 pixels.
- A row of up to `S = 63` pixels needs 16 words, which fits exactly.
- Half 0 = rows 0..7 (addresses `0x00..0x7F`), half 1 = rows 8..15 (`0x80..0xFF`). Output block `b` uses half `b % 2`.
- Port 0 (RW) is used only for writes (`web0 = 0`, `wmask0 = 4'hF`), port 1 (R) only for reads. `csb0 = ~wr_en`, `csb1 = ~rd_en` (active low).
- The wrapper does **not** reorder rows. The order in which the tile drain arrives (bottom to top, 4 columns per wave) is turned into raster storage only by the row/word addresses the controller puts on `wr_row` / `wr_word`.

### Write Side
- **Byte reversal**: lane 0 of `output_stage` holds the *last* column of the group (column 4 or 8) and lane 3 the *first* (column 1 or 5). The wrapper reverses the bytes: memory byte `b` = lane `3-b` = output column `4*word + b`.
- **Padding**: bytes whose `wr_byte_en` bit is 0 are stored as 0. The whole word is always written, so data of an earlier block never survives in a padding byte.
- `wr_byte_en` carries the "narrow pass" information, because `pix_valid` is the same on all four lanes (see `docs/03_output_stage.md`).
- The wrapper does not check that a half has been drained. The controller must not write into a half before `blk_done` of the block that used it.

### Read Side
- `rd_vld <= rd_en`: the data of a read requested in cycle *t* is on `rd_data` **only** in cycle *t+1*.
- The PDK model turns `dout` to X right after the next clock edge, so the consumer must capture `rd_data` at the edge that ends the `rd_vld` cycle. The streamer does this.
- A read of an address written at the edge that ended cycle *t* is correct from a request in cycle *t+1* on.

---

## Output Streamer (`rtl/output_streamer.v`)

### Ports

| Port | Dir. | Width | Meaning |
|------|------|-------|---------|
| `clk` | in | 1 | Clock, rising edge |
| `rst_n` | in | 1 | Asynchronous, active-low reset |
| `out_size` | in | 6 | `S = N-K+1`, `1..63`. Stable from the first `blk_push` of a job until its `last_sent` |
| `blk_push` | in | 1 | One pulse per finished output block |
| `blk_done` | out | 1 | One pulse per block, the half of that block is free again |
| `last_sent` | out | 1 | One pulse after the last output word was transferred |
| `busy` | out | 1 | Blocks pending, read in flight, flush pending or words in the FIFO |
| `rd_en`, `rd_row`, `rd_word` | out | 1 / 4 / 4 | Read port of `output_sram` |
| `rd_data` | in | 32 | Read data of `output_sram` (valid the cycle after `rd_en`) |
| `out_data` | out | 32 | Output word, first pixel in bits `[7:0]`. Forced to 0 when `out_valid == 0` |
| `out_valid` | out | 1 | `out_data` holds a word |
| `out_ready` | in | 1 | The consumer accepts the word |

### Handshakes
- **`blk_push`**: may be raised in the same cycle as the last write of the block into `output_sram` (the read of its first word comes at least one cycle later). Blocks must be pushed in order. At most 2 blocks may be waiting (one per half); `pend` is a 2-bit counter.
- **`blk_done`**: asserted the cycle after the last word of the block was requested from the SRAM. From this cycle on the half may be overwritten, because the data of that last read was already latched out of the SRAM.
- **`last_sent`**: asserted the cycle after the last output word was transferred (`out_valid && out_ready`). The controller can raise `done` from it. The streamer is then ready for a new job (`issued_all` is cleared).
- **`out_valid` / `out_ready`**: `out_valid` is never withdrawn and `out_data` never changes until the transfer, because the words wait in a FIFO register. `out_valid` does not depend combinationally on `out_ready`.

### Read Address Generation
- `cur_row` (0..`S-1`, counts the rows of the whole job) and `cur_word` (0..`w4-1`) walk through the memory in raster order. `rd_row = cur_row[3:0]`, `rd_word = cur_word`.
- `w4 = ceil(S/4)` words per row (1..16). The last word of a row has `vb_last = ((S-1) mod 4) + 1` real bytes, all other words 4.
- `blk_end` is the last word of a row that is row 7 of a block (`cur_row[2:0] == 7`) or the last row of the job. `job_end` is the last word of the last row. At `job_end`, `cur_row` and `cur_word` return to 0.
- A read is issued when `pend != 0`, `!issued_all` and the credit rule holds. One read per cycle at most.

### Credit Rule
- `credit = (count + st1_v) <= 2`: the FIFO entries plus the read in flight plus the new read must fit in the 3-entry FIFO.
- So no word can be lost when `out_ready = 0`, and with `out_ready = 1` the streamer can sustain one read per cycle.

### Merge (Row Padding Removal and Repacking)
- Pipeline register `st1_*` holds the request of the read in flight: valid, number of real bytes `st1_vb`, last flag.
- In the cycle `rd_data` is valid, the padding bytes are masked off (`bmask`), and the new bytes are put behind the carry: `total = carry_len + st1_vb`.
- If `total >= 4`, a full word `comb[31:0]` is pushed into the FIFO and `total - 4` bytes stay in the carry. Otherwise nothing is pushed and the carry grows (0..3 bytes, `carry_data` is 24 bits).
- The carry is kept across row ends, so the output is continuous row-major with no gaps.
- **Last word**: if the job ends with bytes in the carry (`st1_last && new_len != 0`), `flush_pend` is set and the carry is pushed next as `{1'b1, 8'd0, carry_data}` (unused upper bytes are zero) when the FIFO has room. If the last word is full, the `last` flag is set directly on it (`last_m`).

### Output FIFO
- 3 entries of 33 bits (32 data + `last` flag), write pointer, read pointer, `count` (0..3), pointers wrap at 2.
- `out_valid = (count != 0)`, `out_data = fifo[rd_ptr]` (or 0 when empty), `xfer = out_valid && out_ready`.
- `last_sent` is the registered `xfer && head[32]`.

### Example (`S = 5`)
`w4 = 2`, the second word of each row has 1 real byte. The stream is:

| Word | Bytes `[7:0]` first | 
|------|---------------------|
| 0 | row0 p0, p1, p2, p3 |
| 1 | row0 p4, row1 p0, p1, p2 |
| 2 | row1 p3, p4, row2 p0, p1 |
| ... | ... |
| 6 | row4 p4, 0, 0, 0 (flushed, zero padded) |

Total: 25 pixels, `ceil(25/4) = 7` words.

### Word Count and Latency
- Words per job: `ceil(S*S / 4)`.
- From the cycle of `blk_push` (cycle *t*): `pend` is updated in *t+1*, the first read is requested in *t+1*, the data comes in *t+2*, and the first full word is on `out_valid` in *t+3* (when `S >= 4`; for smaller `S` the streamer must read more rows before a word is full).

---

## Test (planned)

`tb/tb_output_sram.v` and `tb/tb_output_streamer.v` are described in `docs/subteam_output.md`. Planned checks, based on the RTL above:

**`tb_output_sram`** (with the PDK SRAM Verilog model)
- Write with lane-reversed `wr_pixels`; the read word has the first column in bits `[7:0]`.
- `wr_byte_en` padding bytes read back as 0, also when an earlier block wrote real data at that address.
- `rd_vld` is high only the cycle after `rd_en`; `rd_data` is captured in that cycle.
- Both halves: write half 1 while half 0 is read, no cross talk.

**`tb_output_streamer`** (testbench models the SRAM read with 1 cycle latency)
- Row-major packing for `S` not a multiple of 4 (for example `S = 63, 62, 61, 15, 5, 1`), compared with a software model.
- Zero-padded last word and exact word count `ceil(S*S/4)`.
- Random `out_ready = 0` stalls: `out_valid` never drops and `out_data` never changes before the transfer.
- `blk_push` ordering: second block pushed while the first is read, `blk_done` timing, the half is not read after `blk_done` is used to overwrite it.
- `last_sent` pulse once per job, and a second job right after the first.

**Not covered / assumptions**
- Writing a half before `blk_done` (the controller's job, not checked by the wrapper).
- `out_size` changing during a job.
- Reset in the middle of a job.

**Run command:**
```bash
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"

iverilog -g2005 -s tb_output_sram     -o tb.vvp rtl/output_sram.v tb/tb_output_sram.v $MACROS && vvp -n tb.vvp | grep -Ev " (Reading|Writing) "
iverilog -g2005 -s tb_output_streamer -o tb.vvp rtl/output_streamer.v tb/tb_output_streamer.v && vvp -n tb.vvp
rm -f tb.vvp
```