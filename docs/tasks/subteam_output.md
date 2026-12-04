# Subteam 2 — Systolic Array to Output Stream

**Scope**: Everything from `systolic_array` (`down_pass[191:0]`) out to the external output stream (`out_data[31:0]`, `out_valid`, `out_ready`).
**Note**: `scaler.v`, `shifter.v`, and `output_stage.v` already have initial drafts — review and revise them to match the new 5-bit `output_mux.v` design.

---

## Files & Responsibilities

| File | Responsibility |
|---|---|
| `rtl/output_mux.v` | **5-bit Multiplexer Director**: Watches Col 1 Row 7 `down_pass`; loads `muxDir <= 5'b01001` when `end == 1` arrives (`counter == 9`), counts up to `01111`, then runs **16 active cycles** (`10000..11111`): `muxDir[4]` drives `sc_en` (and 1-cycle delayed `sh_en`), `muxDir[3]` combinationally selects Cols 1–4 (`0`) then Cols 5–8 (`1`), wraps to `00000`. Always runs 16 cycles (`D2 = 18` total). |
| `rtl/scaler.v` *(revise)* | **Stage 1**: Receives 4× 24-bit lanes directly from `output_mux` (no 8-to-4 mux inside `scaler`), gated by `sc_en`, and computes 33-bit `acc * M + round_bias` (`2^(s-1)` for `s > 0`, `0` for `s == 0`), registered. |
| `rtl/shifter.v` *(revise)* | **Stage 2**: Gated by `sh_en` (1-cycle delayed `sc_en`); computes 33-bit right shift by `cfg_shift` + saturation `min(., 255)`, registered (`pix_valid[3:0]`, `pix_data[31:0]`). |
| `rtl/output_stage.v` *(revise)* | Connects `output_mux` + `scaler` + `shifter` + 4-byte word register (`WB[0..3]`) ready for writing 1 word/cycle into `output_sram`. |
| `rtl/output_sram.v` | Wraps one 1 KB PDK SRAM macro (`sky130_sram_1kbyte_1rw1r_32x256_8`, `256x32`) split into two ping-pong halves (8 rows each). Reorders bottom-to-top tile drains (`r = 7..0`, 4 cols/wave) into raster-order storage. |
| `rtl/output_streamer.v` | Reads finished 8-row halves in raster order from `output_sram`, repacks valid pixels continuously across row boundaries using a 0–3 byte carry register, zero-pads unused bytes of the last word, and enforces `out_valid`/`out_ready` stability (never drops `out_valid` or changes `out_data` while `out_ready == 0`). |

---

## Unit Testbenches & What to Verify

| Testbench | Must Verify |
|---|---|
| `tb/tb_output_stage.v` | Include `rtl/output_mux.v`; verify `muxDir` (`01001 → 01111 → 10000..11111 → 00000`), `sc_en`/`sh_en` timing, and exact match vs `model/gold.py` (`rescale`): `s=0..31`, `M=1..255`, exact `.5` round-half-up, max 33-bit `acc=0xFE0100, M=255, s=31`, saturation at `255`, partial-lane valid, and `en=0` stalls. |
| `tb/tb_output_sram.v` | Ping-pong write/read with PDK SRAM Verilog model (`$MACROS`); bottom-to-top tile writes reading back in raster order; no overwrite before half is drained. |
| `tb/tb_output_streamer.v` | Continuous row-major packing when `(N-K+1)` is not a multiple of 4 (e.g., `O=63, 62, 61, 15`); trailing zero bytes on last word; heavy random `out_ready = 0` stalls (checking `out_valid`/`out_data` hold rule); exact word count $\lceil (N-K+1)^2/4 \rceil$. |

### Quick Run Commands
```bash
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"

iverilog -g2005 -s tb_output_stage    -o tb.vvp rtl/output_mux.v rtl/scaler.v rtl/shifter.v rtl/output_stage.v tb/tb_output_stage.v && vvp -n tb.vvp
iverilog -g2005 -s tb_output_sram     -o tb.vvp rtl/output_sram.v tb/tb_output_sram.v $MACROS && vvp -n tb.vvp | grep -Ev " (Reading|Writing) "
iverilog -g2005 -s tb_output_streamer -o tb.vvp rtl/output_streamer.v tb/tb_output_streamer.v && vvp -n tb.vvp
rm -f tb.vvp
```
