# Subteam 2 — Systolic Array to Output Stream

**Scope**: Everything from `systolic_array` (`down_pass[191:0]`) out to the external output stream (`out_data[31:0]`, `out_valid`, `out_ready`).
**Note**: `mux_director.v`, `scaler.v`, `shifter.v` and `output_stage.v` are implemented and match the 5-bit director design. `output_sram.v` and `output_streamer.v` are described below as planned; their RTL was not part of this update.

---

## Files & Responsibilities

| File | Responsibility |
|---|---|
| `rtl/mux_director.v` | **5-bit Multiplexer Director** (module `mux_director`): watches the bottom-edge bus of Col 1 (`down_pass[191:168]`) for an end packet (`[191:184] == 8'hFF`, valid `[183]`, end `[182]`). When it arrives while idle, loads `director_reg <= {1'b0, down_pass[181:178]}` (the packet's counter, `01001` for Col 1), counts up to `01111`, then runs **16 active cycles** (`10000..11111`): `director_reg[4]` drives `scaler_en`, `director_reg[3]` combinationally selects Cols 1–4 (`0`) then Cols 5–8 (`1`) onto `mux_out[95:0]`, then wraps to `00000`. An end packet seen while the director is running is ignored. Always runs 16 cycles (`D2 = 18` total, counting the scaler and shifter cycles). |
| `rtl/scaler.v` | **Stage 1** (one lane, instantiated 4×): takes one 24-bit lane from `mux_director` (no 8-to-4 mux inside `scaler`), gated by `en`, and registers the 33-bit `acc * M + round_bias` (`2^(s-1)` for `s > 0`, `0` for `s == 0`). It also registers `en` into `shifter_en` (1-cycle delayed `scaler_en`). |
| `rtl/shifter.v` | **Stage 2** (one lane, instantiated 4×): gated by `en` (the scaler's `shifter_en`); registers the 33-bit right shift by `cfg_shift` with saturation `min(., 255)` as `pixel[7:0]`, and `en` as `pix_valid`. |
| `rtl/output_stage.v` | Connects `mux_director` + 4× `scaler` + 4× `shifter`. Outputs `pix_valid[3:0]` and `pixels[31:0]` (`pixels[8*k +: 8]` from lane `k`). There is no separate 4-byte word register: the four registered shifter outputs are the word, ready to be written 1 word/cycle into `output_sram`. There is no stall input, so the logic after it must accept one word every cycle for 16 cycles. |
| `rtl/output_sram.v` *(planned)* | Wraps one 1 KB PDK SRAM macro (`sky130_sram_1kbyte_1rw1r_32x256_8`, `256x32`) split into two ping-pong halves (8 rows each). Reorders bottom-to-top tile drains (`r = 7..0`, 4 cols/wave) into raster-order storage. |
| `rtl/output_streamer.v` *(planned)* | Reads finished 8-row halves in raster order from `output_sram`, repacks valid pixels continuously across row boundaries using a 0–3 byte carry register, zero-pads unused bytes of the last word, and enforces `out_valid`/`out_ready` stability (never drops `out_valid` or changes `out_data` while `out_ready == 0`). |

**Integration notes**
- `cfg_scale` and `cfg_shift` go straight to the scaler and shifter, so they must come from the registers loaded when the job was accepted and stay stable until the last pixel of the pass has left the shifter.
- Lane `k` takes `mux_out[24*k +: 24]`, so lane 0 holds Col 4 (or 8) and lane 3 holds Col 1 (or 5). The column order must be handled in control.
- `systolic_array.bus_out` has Col 1 at `[23:0]`, while `mux_director` expects Col 1 at `down_pass[191:168]`, so the column order must be reversed between them.
- `pix_valid[3:0]` is the same on all four lanes (all high for the 16 cycles). Partial words from narrow passes (fewer than 8 columns) are not marked per lane here; the unused columns are still processed and must be masked or removed downstream.

---

## Unit Testbenches & What to Verify

| Testbench | Must Verify |
|---|---|
| `tb/tb_output_stage.v` *(exists)* | Includes `rtl/mux_director.v`. Checks `director_reg` timing through its effects (no output during load and countdown, then 16 cycles of `pix_valid == 1111` with output one frame after input, then `pix_valid == 0` with the last word held), the Col 1–4 / 5–8 selection, and a spurious end marker ignored mid-pass. Arithmetic is checked against its own `ref_pixel` function (same formula as the RTL) and an independent `spec_pixel` function, not `model/gold.py`: round-half-up with bias, exact `.5` ties (T7), `s=0` and `s=31`, `M=1..255`, max `acc=0xFE0100, M=255, s=31`, saturation at `255`, back-to-back passes, and 10 random passes. Not covered: `init_val = 0`, config change mid-pass. There are no `en=0` stalls (the stage has no stall input) and no partial-lane valid. See `docs/03_output_stage.md`. |
| `tb/tb_output_sram.v` *(planned)* | Ping-pong write/read with PDK SRAM Verilog model (`$MACROS`); bottom-to-top tile writes reading back in raster order; no overwrite before half is drained. |
| `tb/tb_output_streamer.v` *(planned)* | Continuous row-major packing when `(N-K+1)` is not a multiple of 4 (e.g., `O=63, 62, 61, 15`); trailing zero bytes on last word; heavy random `out_ready = 0` stalls (checking `out_valid`/`out_data` hold rule); exact word count $\lceil (N-K+1)^2/4 \rceil$. |

### Quick Run Commands
```bash
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"

iverilog -g2005 -s tb_output_stage    -o tb.vvp rtl/mux_director.v rtl/scaler.v rtl/shifter.v rtl/output_stage.v tb/tb_output_stage.v && vvp -n tb.vvp
iverilog -g2005 -s tb_output_sram     -o tb.vvp rtl/output_sram.v tb/tb_output_sram.v $MACROS && vvp -n tb.vvp | grep -Ev " (Reading|Writing) "
iverilog -g2005 -s tb_output_streamer -o tb.vvp rtl/output_streamer.v tb/tb_output_streamer.v && vvp -n tb.vvp
rm -f tb.vvp tb_output_stage.vcd
```