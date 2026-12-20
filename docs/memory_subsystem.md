# Memory Subsystem (`rtl/image_sram.v`, `rtl/kernel_sram.v`, `rtl/output_sram.v`)

- **Role**: Wraps PDK `sky130_sram_macros` for bulk image, kernel and output storage. There is no `mem_subsys.v` top: the three wrappers are separate modules, each used directly by its block (input and controller for image and kernel, output stream for output).
- **Status**: Complete. All three wrappers are implemented and verified (`tb/tb_input_srams.v`, `tb/tb_output_sram.v`), and the `.lib` fix is applied to the macro libraries used by the flow (see below).
- **Files**: `rtl/image_sram.v`, `rtl/kernel_sram.v`, `rtl/output_sram.v`. All three also use `rtl/clk_gate.v`.
- **Capacity**: **Base 4 KB in 3 macros** (2 KB image ring + 1 KB kernel + 1 KB output); **Overlapped 6 KB in 4 macros** (4 KB image in two units + 1 KB kernel + 1 KB output). Both are within the 8 KB budget.

| Wrapper | Macro | Size | Ports used |
|---------|-------|------|------------|
| `image_sram` | Base: 1 × `sky130_sram_2kbyte_1rw1r_32x512_8` · Overlapped: 2 × | Base: 2 KB (32-row ring, 32 rows × 16 words × 4 B) · Overlapped: 4 KB (64 rows) | Port 0 write or read A, port 1 read B |
| `kernel_sram` | 1 × `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB (256 words, kernel uses 0..63) | Port 0 write only, port 1 read only |
| `output_sram` | 1 × `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB (16 rows × 16 words × 4 pixels) | Port 0 write only, port 1 read only |

## Macros Used
Two of the four PDK macros in `sky130_sram_macros` are used. **Three instances are placed in the Base build and four in the Overlapped build.**

| Spec | `sky130_sram_2kbyte_1rw1r_32x512_8` | `sky130_sram_1kbyte_1rw1r_32x256_8` |
|------|------|------|
| Words × bits | 512 × 32 | 256 × 32 |
| Capacity | 2 KB | 1 KB |
| Address width | 9 bits | 8 bits |
| Size (µm) | 683 × 417 | 480 × 398 |
| Area | 0.28 mm² | 0.19 mm² |
| Ports | 1rw1r: port 0 read or write, port 1 read only | 1rw1r: port 0 read or write, port 1 read only |
| Byte write mask | `wmask0[3:0]`, 4 bytes per word | `wmask0[3:0]`, 4 bytes per word |
| Instances | Base 1 (`u_sram0`); Overlapped 2 (`u_sram0`, `u_sram1`), both in `image_sram` | 2 (`u_sram` in `kernel_sram`, `u_sram` in `output_sram`) |
| Capacity placed | Base 2 KB; Overlapped 4 KB | 2 KB |
| Area placed | Base 0.28 mm²; Overlapped 0.56 mm² | 0.38 mm² |

- **Total placed**: **Base 4 KB, 3 macros, 0.6660 mm²**; **Overlapped 6 KB, 4 macros, 0.9505 mm²** (limit 8 KB). The macro area counts in the PPA area (`design__instance__area__macros`; values from `final/metrics.json` and `final_overlapped/metrics.json`). Per-macro size, capacity and area are the values from the project handout.
- **Pins (both macros)**: port 0 is `clk0`, `csb0`, `web0`, `wmask0[3:0]`, `addr0`, `din0[31:0]`, `dout0[31:0]`. Port 1 is `clk1`, `csb1`, `addr1`, `dout1[31:0]`. `csb` and `web` are active low. The wrappers drive `web0` low only for writes, and use port 0 only for writes in `kernel_sram` and `output_sram`.
- **Read latency**: the address is latched at the clock edge and `dout` is valid in the next cycle only (see Constraints).
- **Not used**: `sky130_sram_1kbyte_1rw1r_8x1024_8` (1 KB, 455 × 446 µm, 0.20 mm²) and `sram_1rw1r_32_256_8_sky130` (1 KB, 376 × 446 µm, 0.17 mm²). The design uses the two macros above.
- **Files per macro**: Verilog model (simulation), LEF, GDS, `.lib` (typical corner only) and SPICE, all from `$PDK/libs.ref/sky130_sram_macros/`. The `.lib` fix below is applied to the two `.lib` files of the macros used.

## Clock Gating
Each macro clock is gated by its own `clk_gate` instance, so a port's clock only toggles in cycles where that port is used.

| Wrapper | Gated clocks | Enable |
|---------|--------------|--------|
| `kernel_sram` | `clk0` and `clk1` | `wr_en` and `rd_en` |
| `image_sram` | `clk0` and `clk1` of each unit | port 0 enable (write or read A of that unit) and `rd1_en` of that unit |
| `output_sram` | `clk0` and `clk1` | `wr_en` and `rd_en` |

## Constraints & `.lib` Fix
- **No flip-flop buffers** for bulk data.
- **Read timing (all three wrappers)**: the request is latched at the rising edge that ends cycle `t`, and the read data is valid **only during cycle `t+1`**. The PDK model turns `dout` to X right after the next edge, so the consumer captures the data at the edge that ends cycle `t+1`. Reads can be issued every cycle.
- The "visible to PE col 0 at `t+2`" figure is this one cycle of SRAM latency plus the capture register in the consumer (row feeder); the wrappers themselves add no extra register on the data path.
- **Writes** are latched at the next rising edge and can be read back on the very next cycle.
- **Byte write mask**: `wr_mask` (image, kernel) is tied to `4'hF` in normal use. The output wrapper always writes the full word and zeroes padding bytes itself.
- **`.lib` fix (applied)**: the `.lib` files of the two macros used (`sky130_sram_2kbyte_1rw1r_32x512_8`, `sky130_sram_1kbyte_1rw1r_32x256_8`) are copied into `config/lib/`, with `max_transition` on `addr0`, `addr1`, `wmask0` changed from `0.04` to `0.5` to avoid LibreLane `RSZ-0090`. The flow configuration (`config/config.json`, `config/config_overlapped.json`) points to these copies. Side effect: the timing tables stop at 0.04 ns, so slower edges are extrapolated. This is documented in `docs/design.md`.

## Image SRAM (`rtl/image_sram.v`)
- **Layout (Base)**: one 2 KB macro used as a **32-row ring**: image row `r` is stored in slot `r % 32`, 16 words per row. The 9-bit macro address is `{row[4:0], word[3:0]}`; the `*_unit` inputs are ignored. At most 23 rows (`8 + K − 1`, `K = 16`) are live at once, so 32 slots are enough.
- **Layout (Overlapped)**: 64 rows × 16 words over two macros. Row `r` lives in macro `base_unit ^ r[5]` (rows 0..31 and 32..63 relative to `base_unit`); the address is the same `{row[4:0], word[3:0]}`. The caller passes the unit bit separately (`wr_unit`, `rd0_unit`, `rd1_unit`).
- **Base write/read arbitration**: read A and the write share port 0 of the single macro (`addr0 = wr_en ? wr_addr : rd0_addr`). The wrapper has no drop logic and no `rd*_unit_q` registers (0 wrapper flip-flops; `rd0_data` / `rd1_data` come straight from the macro). Instead the controller grants every write with the registered `img_allow` (ring slot free, reader idle, no pass starting), so a write and a read A never coincide. The unit-select and write-priority rules below describe the Overlapped wrapper.
- **Port 0** of each macro serves the write (`wr_en`) or read A (`rd0_en`). **A write has priority**: while `wr_en` is 1, a read A request is dropped (no data comes back and the unit register is not updated).
- **Port 1** of each macro serves read B (`rd1_en`). It is read-only and **never blocked by a write**.
- Registered unit-select bits (`rd0_unit_q`, `rd1_unit_q`, async reset by `rst_n`) mux the macro `dout` onto `rd0_data` / `rd1_data` in the cycle after the request. Consecutive reads may alternate units every cycle on both ports.

| Port | Signals | Meaning |
|------|---------|---------|
| Write | `wr_en`, `wr_unit`, `wr_addr[8:0]`, `wr_data[31:0]`, `wr_mask[3:0]` | Port 0 write |
| Read A | `rd0_en`, `rd0_unit`, `rd0_addr[8:0]`, `rd0_data[31:0]` | Port 0 read, only when `wr_en == 0` |
| Read B | `rd1_en`, `rd1_unit`, `rd1_addr[8:0]`, `rd1_data[31:0]` | Port 1 read, independent of writes |

## Kernel SRAM (`rtl/kernel_sram.v`)
- 256 × 32-bit words; the kernel uses addresses `0..63`.
- Port 0 only writes (`wr_en`, `wr_addr[7:0]`, `wr_data`, `wr_mask`). Port 1 only reads (`rd_en`, `rd_addr[7:0]`, `rd_data`, valid in the cycle after `rd_en`).
- No reset and no output register: `rd_data` is the macro `dout1` directly.

## Output SRAM (`rtl/output_sram.v`)
- **Role**: Holds the finished output pixels until the output stream sends them.
- **Layout**: 16 rows × 16 words, 4 pixels per word. Address `{row[3:0], word[3:0]}`, where `row` = output row `% 16` and `word` = first output column `/ 4`.
- **Halves**: rows 0..7 are half 0 and rows 8..15 are half 1; they are used in turns (output block `b` uses half `b % 2`). The controller does not write a half before the streamer has finished reading it, and the wrapper itself does not check this. The full-design monitor (`tb/tb_top_monitor.v`) checks it.
- **Write side**: `wr_pixels` is the `output_stage` word (lane `k` = `wr_pixels[8*k +: 8]`, lane 0 = last column of the group). The bytes are reversed here, so memory byte `b` holds output column `4*word + b` and the first pixel is in bits `[7:0]` of the word. `wr_byte_en[b]` marks real pixels; the other bytes are stored as `0`. The whole word is always written, so stale data of an earlier block never survives.
- **Read side**: `rd_en`, `rd_row`, `rd_word` give `rd_data` one cycle later, with `rd_vld` high in that cycle (`rd_vld` is `rd_en` delayed by one clock, async reset by `rst_n`).

| Port | Signals |
|------|---------|
| Write | `wr_en`, `wr_row[3:0]`, `wr_word[3:0]`, `wr_pixels[31:0]`, `wr_byte_en[3:0]` |
| Read | `rd_en`, `rd_row[3:0]`, `rd_word[3:0]`, `rd_data[31:0]`, `rd_vld` |

## Tests
Both testbenches use the PDK SRAM Verilog model, drive inputs on the falling edge and check data at the edge that ends the cycle after the request, like the real consumers. Both pass.

**`tb/tb_input_srams.v`** (`kernel_sram` and `image_sram`). Prints `tb_input_srams: ALL TESTS PASSED`.
| Step | What it covers |
|------|----------------|
| 1 | `kernel_sram`: write 64 words, read all back, partial byte mask on address 5 (`4'b0101`) |
| 2 | `image_sram`: write 64 rows × 4 words across unit 0 and unit 1 |
| 3 | Dual-port reads in the same cycle: cross-unit, same-unit, and back-to-back unit switch |
| 4 | Max address `9'h1FF` in both units, with the read on the cycle right after the write |
| 5 | 16 reads every cycle on both ports, alternating units, checked at the capture edge |
| 6 | Port B read of unit 1 while port 0 writes unit 0 in the same cycle |
| 7 | `image_sram` byte mask (`4'b1010`) |

**`tb/tb_output_sram.v`**: self-checking against a golden array. Prints `ALL TESTS PASSED (547 checks verified, 0 errors)`.
| Test | What it covers |
|------|----------------|
| T1 | All 256 words written with random pixels and read back; explicit byte-order check (`32'h11223344` is stored as `32'h44332211`) |
| T2 | All 16 byte-enable patterns over old data: unused bytes read back as `0` |
| T3 | Overwrite of one address returns the newest data |
| T4 | Half 1 written every cycle while half 0 is read every cycle, then half 1 read back |
| T5 | 40 random reads with gaps: `rd_vld` is high exactly one cycle after `rd_en`, never without a request |

**Run commands:**

The wrappers instantiate `clk_gate`, so `rtl/clk_gate.v` is part of each compile.

```bash
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"

iverilog -g2005 -s tb_input_srams -o tb_in_sram.vvp rtl/clk_gate.v rtl/kernel_sram.v rtl/image_sram.v tb/tb_input_srams.v $MACROS
vvp -n tb_in_sram.vvp | grep -Ev " (Reading|Writing) "
rm -f tb_in_sram.vvp

iverilog -g2005 -s tb_output_sram -o tb_out_sram.vvp rtl/clk_gate.v rtl/output_sram.v tb/tb_output_sram.v $MACROS
vvp -n tb_out_sram.vvp | grep -Ev " (Reading|Writing) "
rm -f tb_out_sram.vvp
```

Or run everything with `make unit`.