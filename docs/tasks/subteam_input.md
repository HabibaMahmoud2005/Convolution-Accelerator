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
| `rtl/input_loader.v` | Implements `in_valid`/`in_ready` handshake. Counts $\lceil K^2/4 \rceil$ kernel words then $\lceil N^2/4 \rceil$ image words (image starts on a new word). Uses a **0–3 byte carry register** to convert continuous input words into row-aligned SRAM words (`STR = ceil(N/4)*4`): normal cycle consumes 1 input word; **1-cycle flush** (`in_ready = 0`) flushes a mid-word row boundary with trailing zero-padding. |
| `rtl/kernel_sram.v` | Wraps `sky130_sram_1kbyte_1rw1r_32x256_8` (`256x32`, 1 KB) for kernel weights (max $16 \times 16 = 256\text{ B}$). Handles active-low `csb`/`web` and 2-cycle read timing. |
| `rtl/image_sram.v` | Wraps two `sky130_sram_2kbyte_1rw1r_32x512_8` macros (4 KB total, `unit = r[5]`, `addr = {r[4:0], word[3:0]}`). Uses `1rw1r` dual read ports for 2 reads/cycle during compute; handles 2-cycle read latency. |
| `rtl/row_feeder.v` | 8 row lanes (`R1..R8`), each with a 4-byte staging/shift register. Unpacks 32-bit words from `image_sram` into 1 pixel/cycle per row, skipping leading junk bytes when `C0 % 4 != 0`, and drives `x_in[63:0]` into `systolic_array` with `r`-cycle row skew. No `en`/stall port or holding buffer (Option B). |
| `rtl/kernel_gate.v` | Single column kernel gate: `elem` counter (`K-1` down to `0`) and `gap` counter (`L-K` idle cycles), plus combinational `pop_next` lookahead and 24-bit packetizer (`{8'hFF, valid, end, counter_seed, 2'b00, weight}`). Drives `24'hFF0000` when closed/idle; no `en` port. |
| `rtl/kernel_feeder.v` | Instantiates Col 0's 4-byte register, Cols 1–7's 2-byte mini-registers (`2*c` column skew), and 8 `kernel_gate` instances (seeds `1,3,5,7` for cols `0..3` and `4..7`) driving `w_in[191:0]`. Uses timed SRAM reads matching simulator `kreads` (no prefetch buffer, no `en` port). |

*(Also create `config/lib/<macro>_TT_1p8V_25C.lib` copies with `max_transition = 0.5` on `addr0`, `addr1`, `wmask0`.)*

---

## Unit Testbenches & What to Verify

| Testbench | Must Verify |
|---|---|
| `tb/tb_input_loader.v` | Exact word counts for odd/even $K$ ($K=2,3,16$) and $N$ ($N=16,17,20,64$); flush cycles (`in_ready = 0` when $N \bmod 4 \ne 0$) and `{r[4:0], word[3:0]}` addressing; random `in_valid = 0` gaps; back-to-back jobs without reset. |
| `tb/tb_input_srams.v` | Read/write with PDK SRAM Verilog models (`$MACROS`); 2-cycle read latency; simultaneous 2-port reads on `image_sram`; byte write masks (`wmask`). |
| `tb/tb_feeders.v` | `row_feeder` + `kernel_gate` + `kernel_feeder` together: `r`-cycle row skew, `C0 % 4 != 0` junk-byte skip, `2*c` col skew, `L - K` kernel gaps, `end=1` with exact seeds (`1,3,5,7`), idle `24'hFF0000`, exact read count = $\lceil K^2/4 \rceil$, and $\le 2$ image reads per cycle in tile mode (`tb_input_to_array.v`). |

### Quick Run Commands
```bash
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"

iverilog -g2005 -s tb_input_loader -o tb.vvp rtl/input_loader.v tb/tb_input_loader.v && vvp -n tb.vvp
iverilog -g2005 -s tb_input_srams  -o tb.vvp rtl/kernel_sram.v rtl/image_sram.v tb/tb_input_srams.v $MACROS && vvp -n tb.vvp | grep -Ev " (Reading|Writing) "
iverilog -g2005 -s tb_feeders      -o tb.vvp rtl/row_feeder.v rtl/kernel_gate.v rtl/kernel_feeder.v tb/tb_feeders.v && vvp -n tb.vvp
rm -f tb.vvp
```
