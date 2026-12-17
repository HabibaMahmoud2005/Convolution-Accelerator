# Subteam 2 — Systolic Array to Output Stream

**Scope**: Everything from `systolic_array` (`down_pass[191:0]`) out to the external output stream (`out_data[31:0]`, `out_valid`, `out_ready`).
**Optimizations**: the scaler was optimized (#9, 2-stage with a pre-computed rounding bias); all optimizations are described in `docs/optimization.md`.
**Note**: All six RTL files below are implemented: `mux_director.v`, `scaler.v`, `shifter.v` and `output_stage.v` (5-bit director design), plus `output_sram.v` and `output_streamer.v`. Only the testbenches of the SRAM and the streamer are still planned.

```
systolic_array -> mux_director -> 4x scaler -> 4x shifter -> output_sram -> output_streamer -> out_data/out_valid/out_ready
                  \_____________ output_stage ____________/   (ping-pong)    (raster, repack)
```

---

## Files & Responsibilities

| File | Responsibility |
|---|---|
| `rtl/mux_director.v` | **5-bit Multiplexer Director** (module `mux_director`): watches the bottom-edge bus of Col 1 (`down_pass[191:168]`) for an end packet (`[191:184] == 8'hFF`, valid `[183]`, end `[182]`). When it arrives while idle, loads `director_reg <= {1'b0, down_pass[181:178]}` (the packet's counter, `01001` for Col 1), counts up to `01111`, then runs **16 active cycles** (`10000..11111`): `director_reg[4]` drives `scaler_en`, `director_reg[3]` combinationally selects Cols 1–4 (`0`) then Cols 5–8 (`1`) onto `mux_out[95:0]`, then wraps to `00000`. An end packet seen while the director is running is ignored. Always runs 16 cycles (`D2 = 19` total, counting the 2 scaler cycles and 1 shifter cycle; it was 18 before optimization #9). |
| `rtl/scaler.v` | **Stage 1** (one lane, instantiated 4×), now a **2-stage pipeline** (optimization #9, see `docs/optimization.md`): takes one 24-bit lane from `mux_director` (no 8-to-4 mux inside `scaler`), gated by `en`. Cycle 1 registers the 32-bit product `acc * M` (`prod_r`); cycle 2 registers the 33-bit `prod_r + cfg_bias` (`s1_scaled`). `cfg_bias` is the rounding bias (`2^(s-1)` for `s > 0`, `0` for `s == 0`), computed once per job by the controller, so the scaler no longer decodes `cfg_shift`. `en` is delayed by 2 cycles into `shifter_en`. |
| `rtl/shifter.v` | **Stage 2** (one lane, instantiated 4×): gated by `en` (the scaler's `shifter_en`); registers the 33-bit right shift by `cfg_shift` with saturation `min(., 255)` as `pixel[7:0]`, and `en` as `pix_valid`. |
| `rtl/output_stage.v` | Connects `mux_director` + 4× `scaler` + 4× `shifter`; takes `cfg_bias` from the controller and fans it out to the scalers. Outputs `pix_valid[3:0]` and `pixels[31:0]` (`pixels[8*k +: 8]` from lane `k`). There is no separate 4-byte word register: the four registered shifter outputs are the word, written 1 word/cycle into `output_sram`. There is no stall input, so the logic after it must accept one word every cycle for 16 cycles. |
| `rtl/output_sram.v` | Wraps one 1 KB PDK SRAM macro (`sky130_sram_1kbyte_1rw1r_32x256_8`, 256×32). Address = `{row[3:0], word[3:0]}` (16 rows × 16 words × 4 pixels), split into two ping-pong halves of 8 rows (rows 0..7 = half 0, rows 8..15 = half 1; output block `b` uses half `b % 2`). Port 0 writes only, port 1 reads only. On write it reverses the lane order into column order (memory byte `b` = output column `4*word + b`) and stores bytes with `wr_byte_en = 0` as 0 (padding). The raster order comes from the row/word addresses given by the controller; the wrapper itself does not reorder and does not check that a half is free. Read data is valid only in the cycle after `rd_en` (`rd_vld`). |
| `rtl/output_streamer.v` | Reads finished blocks (8 output rows) from `output_sram` in raster order, drops the padding bytes of each row (`S = N-K+1` pixels in `ceil(S/4)` words) and repacks the pixels continuously across row ends with a 0–3 byte carry register; the last word is zero-padded (flush). Words wait in a 3-entry FIFO, so `out_valid` is never withdrawn and `out_data` never changes while `out_ready == 0`. A credit rule (`FIFO count + read in flight <= 2`) decides when a read may be issued. Handshake with the controller: `blk_push` in (block finished, max 2 pending), `blk_done` out (half free again), `last_sent` out (last word transferred), `busy` out. See `docs/04_output_stream.md`. |

**Integration notes**
- `cfg_scale` and `cfg_bias` go to the scaler and `cfg_shift` to the shifter, so they must come from the registers loaded when the job was accepted (`job_M`, `job_bias`, `job_s`) and stay stable until the last pixel of the pass has left the shifter. `job_bias` (31 bits) is computed in the controller on the accept edge, once per job.
- Optimization #9 adds 1 cycle between the end packet and `pix_valid` (3 cycles after `scaler_en`). Everything downstream follows `pix_valid`, so only the job cycle counts change (about +1 per job); see `docs/optimization.md`.
- Lane `k` takes `mux_out[24*k +: 24]`, so lane 0 holds Col 4 (or 8) and lane 3 holds Col 1 (or 5). `output_sram` reverses the bytes on write, so memory byte `b` is column `4*word + b`.
- `systolic_array.bus_out` has Col 1 at `[23:0]`, while `mux_director` expects Col 1 at `down_pass[191:168]`, so the column order must be reversed between them.
- `pix_valid[3:0]` is the same on all four lanes (all high for the 16 cycles). Partial words from narrow passes (fewer than 8 columns) are not marked per lane; the controller must give `wr_byte_en` to `output_sram` so unused columns are stored as 0 and removed by the streamer.
- **Write control** (controller): `wr_en` follows `pix_valid`; `wr_row` / `wr_word` place each word in raster position (rows come out of a tile bottom to top, 4 columns per wave); `wr_pixels = pixels`.
- **Block handshake**: after the last word of an 8-row block is written (the same cycle is allowed) the controller pulses `blk_push`. It must not write a half again before `blk_done` of the block that used it. At most 2 blocks can be pending.
- `out_size = S = N-K+1` (`1..63`) must be stable from the first `blk_push` of a job until `last_sent`; the controller raises `done` from `last_sent`.
- The streamer reads every word that was written, so the number of output words per job is `ceil(S*S/4)`.

---

## Unit Testbenches & What to Verify

| Testbench | Must Verify |
|---|---|
| `tb/tb_output_stage.v` *(exists)* | Includes `rtl/mux_director.v`. Checks `director_reg` timing through its effects (no output during load and countdown, then 16 cycles of `pix_valid == 1111` with output two frames after input, 2 drain cycles with the last two words, then `pix_valid == 0` with the last word held), the Col 1–4 / 5–8 selection, and a spurious end marker ignored mid-pass. Arithmetic is checked against its own `ref_pixel` function (same formula as the RTL) and an independent `spec_pixel` function, not `model/gold.py`: round-half-up with bias, exact `.5` ties (T7), `s=0` and `s=31`, `M=1..255`, max `acc=0xFE0100, M=255, s=31`, saturation at `255`, back-to-back passes, and 10 random passes. It drives `cfg_bias` from `cfg_shift`. Not covered: `init_val = 0`, config change mid-pass. There are no `en=0` stalls (the stage has no stall input) and no partial-lane valid. See `docs/03_output_stage.md`. |
| `tb/tb_scaler.v` *(new)* | Unit test of the 2-stage `scaler`: result and `shifter_en` exactly 2 cycles after the input, value `acc*M + bias` for `s=0`, `s=31`, `M=255`, `acc=0xFFFFFF`, 16 back-to-back enables, junk input while `en=0`, config changing after the job starts. |
| `tb/tb_output_sram.v` *(planned)* | With the PDK SRAM Verilog model (`$MACROS`): write with lane-reversed `wr_pixels` and read the words back with the first column in bits `[7:0]`; `wr_byte_en` padding bytes read back as 0 even over old data; `rd_vld` only in the cycle after `rd_en`; both halves used in turns without cross talk. |
| `tb/tb_output_streamer.v` *(planned)* | Continuous row-major packing when `S = N-K+1` is not a multiple of 4 (e.g., `S=63, 62, 61, 15, 5, 1`); trailing zero bytes on the last word; heavy random `out_ready = 0` stalls (checking the `out_valid`/`out_data` hold rule); exact word count $\lceil S^2/4 \rceil$; `blk_push` / `blk_done` ordering with 2 blocks pending; one `last_sent` per job and a second job right after. The testbench models the SRAM read with 1 cycle latency. See `docs/04_output_stream.md`. |

### Quick Run Commands
```bash
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"

iverilog -g2005 -s tb_output_stage    -o tb.vvp rtl/mux_director.v rtl/scaler.v rtl/shifter.v rtl/output_stage.v tb/tb_output_stage.v && vvp -n tb.vvp
iverilog -g2005 -s tb_scaler          -o tb.vvp rtl/scaler.v tb/tb_scaler.v && vvp -n tb.vvp
iverilog -g2005 -s tb_output_sram     -o tb.vvp rtl/output_sram.v tb/tb_output_sram.v $MACROS && vvp -n tb.vvp | grep -Ev " (Reading|Writing) "
iverilog -g2005 -s tb_output_streamer -o tb.vvp rtl/output_streamer.v tb/tb_output_streamer.v && vvp -n tb.vvp
rm -f tb.vvp tb_output_stage.vcd
```