# Subteam 1 — Input Stream to Systolic Array

**Scope**: Everything from the external input stream (`in_data`, `in_valid`, `in_ready`) up to `systolic_array` (`x_in[63:0]`, `w_in[191:0]`).
**6 KB Chip-Wide SRAM Plan ($\le 8\text{ KB}$ limit)**:
- **Image SRAM**: $2 \times 2\text{ KB} = 4\text{ KB}$ (`sky130_sram_2kbyte_1rw1r_32x512_8` × 2; Unit 0 = rows `0..31`, Unit 1 = rows `32..63`, 16 words × 32 rows each, `addr = {r[4:0], word[3:0]}`).
- **Kernel SRAM**: $1\text{ KB}$ (`sky130_sram_1kbyte_1rw1r_32x256_8` × 1).
- **Output SRAM**: $1\text{ KB}$ (owned by Subteam 2).

---

## Files & Responsibilities

| File | Responsibility |
|---|---|
| `rtl/input_loader.v` | Implements `in_valid`/`in_ready` handshake. Counts $\lceil K^2/4 \rceil$ kernel words then $\lceil N^2/4 \rceil$ image words (image starts on a new word). Uses a **0–3 byte carry register** to convert continuous input words into row-aligned SRAM words. Every image row gets a fixed slot of **16 words** (`addr = {r[4:0], col[5:2]}`, unit = `r[5]`); the bytes after column `N-1` in the row's last word are written as 0. Normal cycle consumes 1 input word; **1-cycle flush** (`in_ready = 0`) writes a row end from the carry register alone. |
| `rtl/kernel_sram.v` | Wraps `sky130_sram_1kbyte_1rw1r_32x256_8` (`256x32`, 1 KB) for kernel weights (max $16 \times 16 = 256\text{ B}$). Port 0 = write only, Port 1 = read only. Handles active-low `csb`/`web` and the read timing (see contracts). |
| `rtl/image_sram.v` | Wraps two `sky130_sram_2kbyte_1rw1r_32x512_8` macros (4 KB total, `unit = r[5]`, `addr = {r[4:0], word[3:0]}`). Port 0 = loader write **or** read port A (write has priority); Port 1 = read port B, independent of writes. 2 reads/cycle during compute. |
| `rtl/row_feeder.v` | 8 row lanes (`R0..R7`), each a 4-byte staging/shift register: a load replaces the register (load beats shift; `ld0` beats `ld1`), a shift moves out 1 pixel; `x_in[8*r +: 8]` is byte 0 of lane `r`. Optional leading-byte skip (`ld*_skip`, unused in tile mode because `C0 % 8 == 0`). **It does not generate addresses, the row skew or the load/shift timing** — see "Image read schedule" below. No `en`/stall port or holding buffer (Option B). |
| `rtl/kernel_gate.v` | Single column kernel gate: `elem` counter (`K-1` down to `0`) and `gap` counter (`L-K` idle cycles), plus combinational `pop_next` lookahead and 24-bit packetizer (`{8'hFF, valid, end, counter_seed, 2'b00, weight}`). Drives `24'hFF0000` when closed/idle; no `en` port. |
| `rtl/kernel_feeder.v` | Instantiates Col 0's 4-byte register, Cols 1–7's 2-byte mini-registers (`2*c` column skew), and 8 `kernel_gate` instances (seeds `1,3,5,7` for cols `0..3` and `4..7`) driving `w_in[191:0]`. Uses timed SRAM reads matching simulator `kreads` (no prefetch buffer, no `en` port). |
| `rtl/image_reader.v` | Image read schedule: on `start_pass` (same pulse as `kernel_feeder`) it latches `R0, C0, sr, sc, K` and drives `image_sram` read ports A/B and `row_feeder` `ld*_en/ld*_row/shift_en` for the whole pass. Also outputs `pass_gap = L - K` for `kernel_feeder.cfg_gap`. All outputs registered; 142 flip-flops. See below. |

*(Also create `config/lib/<macro>_TT_1p8V_25C.lib` copies with `max_transition = 0.5` on `addr0`, `addr1`, `wmask0`.)*

---

## Tile Mapping (one pass)

- PE(r,c) computes `out[R0+r][C0+c]` (output-stationary). `sr`, `sc` = active rows/columns of the tile (1..8).
- `Lr = sc + K - 1` pixels per input row are needed; **`L = ceil(Lr/4)*4`** pixels are streamed so every kernel row starts on a word boundary. Kernel gap = `L - K` (0..10).
- Lane `r` streams input rows `R0+r+i` (`i = 0..K-1`), `L` pixels each from column `C0`. Column `c` gets the kernel stream `2c` cycles late, so in PE(r,c) weight `m = i*L + j` meets pixel `m + c` of lane `r` = `X[R0+r+i][C0+c+j]`.

## Timing Contracts (must hold for the controller and `image_reader.v`)

Let `s` be the cycle in which `start_pass` is high.

1. **Job start / configuration**: `input_loader` samples `cfg_image_size`/`cfg_kernel_size` on the edge where `start_load` is 1. The testbench changes `cfg_*` right after the accept edge, so either drive `start_load = start && ready` (the accept edge itself) or connect the loader's cfg inputs to the controller's **latched** configuration (preferred).
2. **SRAM read data is valid for one cycle only**: a read requested in cycle `t` has its data in cycle `t+1` only (the PDK model sets `dout` to X 1 ns after every rising edge). The consumer must capture it on the edge that ends cycle `t+1`. Therefore nothing may stall the feeders or the array once a pass has started (Option B); `out_ready` back-pressure is absorbed before a pass starts.
3. **`start_pass` only when `kernel_feeder.busy == 0`**: `start_pass` clears the column-skew pipes, so it must not arrive while columns 1–7 are still streaming.
4. **Kernel timing**: weight `m` reaches PE(0,0) in cycle `s + 4 + m`, PE(r,c) in cycle `s + 4 + m + r + 2c`.
5. **Pixel timing**: pixel `n` of lane `r` must be on `x_in[r]` in cycle `s + 4 + n + r`. For a word whose first pixel is `n`: SRAM read in cycle `s + 2 + n + r`, `ld_en` in cycle `s + 3 + n + r`.

## Image Read Schedule (`image_reader.v`)

- Because `L` is a multiple of 4 and `C0` a multiple of 8, lane `r` needs a new word exactly when `(t + 3 - r) mod 4 == 0`: in every cycle exactly one lane of rows 0–3 and one lane of rows 4–7 need a word. So **port A always serves rows 0–3 and port B rows 4–7**: no arbiter, and "≤ 2 reads/cycle" holds by construction.
- Lane `r` is lane 0 delayed by `r` cycles with row offset `+r`: keep one `(i, q)` counter for lane 0 and an 8-stage delay line of `(i, q, valid)` (no divide by `L`).
- Read only words with `q < Lr` (never past column `N-1`), so unwritten SRAM words are never read (an X there would poison PE `director` in gate-level simulation).
- Controller wiring per pass: `image_reader.start_pass = kernel_feeder.start_pass`, `kernel_feeder.cfg_gap = image_reader.pass_gap`, `kernel_feeder.cfg_active_cols = sc`; `row_feeder.ld*_data = image_sram.rd*_data`, `row_feeder.ld*_skip = 0`. Give `start_pass` only when both modules report `busy == 0`.

---

## Unit Testbenches & What to Verify

| Testbench | Must Verify |
|---|---|
| `tb/tb_input_loader.v` | Exact word counts for odd/even $K$ and $N$ (16..64, every `N % 4`, incl. 61–63); exact flush-cycle count (`in_ready = 0`) and `{r[4:0], word[3:0]}` addressing; full speed and random `in_valid = 0` gaps; no stray writes outside the expected words; back-to-back jobs without reset. |
| `tb/tb_input_srams.v` | Read/write with PDK SRAM Verilog models (`$MACROS`); reads every cycle on both ports with unit switching, checked at the capture edge; port B read during a port A write; byte write masks (`wmask`) on both wrappers. |
| `tb/tb_image_reader.v` | Every output of `image_reader`, every cycle, against the reference schedule: K = 2..16 × sr = 1..8 × sc = 1..8 at 4 tile positions (3840 passes, incl. rows crossing 32 and the last row/column), read count, `pass_gap`, cfg latched on `start_pass`, `busy` covering all activity, reset values. |
| `tb/tb_feeders.v` | `row_feeder` (load beats shift, `ld0` beats `ld1`, skip) + `kernel_gate` + `kernel_feeder`: every `(K, sc)` configuration (120 passes), `2*c` col skew, `L - K` kernel gaps, `end=1` with exact seeds (`1,3,5,7`), idle `24'hFF0000` (also in reset), exact read count = $\lceil K^2/4 \rceil$, `start_pass` never while busy. |
| `tb/tb_input_to_array.v` | Whole Subteam 1 path into `systolic_array`, with `image_reader` driving the image side (the testbench only gives one `start_pass` per tile): tiles of every width, all-255 data with $K=16$, full jobs (every tile), no X on `x_in`/`w_in` while weights are valid. |

### Quick Run Commands
```bash
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"

iverilog -g2005 -s tb_input_loader   -o tb.vvp rtl/input_loader.v tb/tb_input_loader.v && vvp -n tb.vvp
iverilog -g2005 -s tb_input_srams    -o tb.vvp rtl/kernel_sram.v rtl/image_sram.v tb/tb_input_srams.v $MACROS && vvp -n tb.vvp | grep -Ev " (Reading|Writing) "
iverilog -g2005 -s tb_feeders        -o tb.vvp rtl/row_feeder.v rtl/kernel_gate.v rtl/kernel_feeder.v rtl/kernel_sram.v tb/tb_feeders.v $MACROS && vvp -n tb.vvp | grep -Ev " (Reading|Writing) "
iverilog -g2005 -s tb_image_reader   -o tb.vvp rtl/image_reader.v tb/tb_image_reader.v && vvp -n tb.vvp
iverilog -g2005 -s tb_input_to_array -o tb.vvp rtl/input_loader.v rtl/kernel_sram.v rtl/image_sram.v rtl/image_reader.v rtl/row_feeder.v rtl/kernel_gate.v rtl/kernel_feeder.v rtl/pe.v rtl/systolic_array.v tb/tb_input_to_array.v $MACROS && vvp -n tb.vvp | grep -Ev " (Reading|Writing) "
rm -f tb.vvp
```
