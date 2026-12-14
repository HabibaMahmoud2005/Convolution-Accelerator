# 03 — Output Stage (`rtl/output_stage.v`)

- **Role**: Selects 4 of the 8 drained column buses per cycle, rescales each 24-bit accumulated sum to an 8-bit pixel, and presents 4 pixels per cycle with a valid flag per lane.
- **Status**: Implemented & Verified (`tb/tb_output_stage.v`)
- **Files**: `rtl/output_stage.v` (top), `rtl/mux_director.v`, `rtl/scaler.v`, `rtl/shifter.v`
- **Optimization applied**: #9 *Fix Scaler* (pre-computed rounding bias + 2-stage scaler). It adds 1 cycle of latency and the `cfg_bias` port. Details and results are in `docs/optimization.md`.

## Ports

| Port | Dir. | Width | Meaning |
|------|------|-------|---------|
| `clk` | in | 1 | Clock, rising edge |
| `rst_n` | in | 1 | Asynchronous, active-low reset |
| `cfg_scale` | in | 8 | $M$, `1..255` |
| `cfg_shift` | in | 5 | $s$, `0..31` (used by the shifter only) |
| `cfg_bias` | in | 31 | Rounding bias `s == 0 ? 0 : 2^(s-1)`, computed **once per job** by the controller (`job_bias`) and shared by the 4 scalers |
| `down_pass` | in | 192 | Eight 24-bit column buses from the systolic array; column 1 is at `[191:168]`, column 8 at `[23:0]` |
| `pix_valid` | out | 4 | One valid flag per lane |
| `pixels` | out | 32 | One 8-bit pixel per lane: `pixels[8*k +: 8]` |

- This module has no `out_data`, `out_valid` or `out_ready`. Packing the pixels into output words, the output stream handshake and back pressure belong to the blocks after it.
- There is no back pressure inside the stage: once the director starts, it produces one 4-pixel group per cycle for 16 cycles. The logic after it must accept every group, or the array and director must be frozen together.
- `cfg_scale` and `cfg_bias` are used by the scaler, `cfg_shift` by the shifter. All three must be held stable (taken from the registers `job_M`, `job_bias`, `job_s` loaded when the job was accepted) until the last pixel of the pass has left the shifter.

## Rescaling Rule
$$\text{out} = \min\left(\text{round}\left(\frac{\text{acc} \times M}{2^s}\right),\, 255\right)$$
- $M$ (`cfg_scale`): `1..255`
- $s$ (`cfg_shift`): `0..31`
- Exact halves ($x.5$) round **up**: implemented as `(acc * M + bias) >> s`, then clamped to `255`, where `bias = (s > 0 ? (1 << (s - 1)) : 0)` is computed once when the job is accepted (`cfg_bias`), not in every cycle.
- Widths: `acc` is 24 bits (max sum `0xFE0100`), the product `acc * M` is 32 bits (max 4,244,832,000), and the product plus rounding bias is 33 bits, so nothing overflows.
- Saturation: the output is `255` if any of bits `[32:8]` of the shifted value is 1, otherwise bits `[7:0]`. No lower clamp is needed because all values are unsigned.

## Pipeline

```
down_pass --> mux_director (comb. 8-to-4) --> 4x scaler (2 cycles: mult, add) --> 4x shifter (1 cycle) --> pix_valid / pixels
                   |  scaler_en = director[4]        |  shifter_en                          |  pix_valid
```

| Stage | Module | Latency | What it does |
|-------|--------|---------|--------------|
| Select | `mux_director` | 0 cycles (combinational) | Picks columns 1–4 or 5–8 with `director_reg[3]` |
| Scale, stage 1 | `scaler` (×4) | 1 cycle | Registers the 32-bit product `acc_in * cfg_scale` (`prod_r`) when `en` is 1; delays `en` (`en_s1`) |
| Scale, stage 2 | `scaler` (×4) | 1 cycle | Registers `prod_r + cfg_bias` (33 bits, `s1_scaled`) when `en_s1` is 1; forwards `en_s1` to `shifter_en` |
| Shift | `shifter` (×4) | 1 cycle | Registers `min(scaled >> cfg_shift, 255)` when `en` is 1; forwards `en` to `pix_valid` |

- `pix_valid` rises 3 cycles after `scaler_en` (was 2 before optimization #9) and is high for 16 cycles. All four lanes have the same valid timing.
- Scaler and shifter data registers only update while their enable is 1; the enable (valid) registers update every cycle.

## Mux / Director (`rtl/mux_director.v`)

- **Trigger**: `end_of_kernel` is true when `down_pass[191:184] == 8'hFF` and `down_pass[183]` (valid) and `down_pass[182]` (end) are 1, that is the end packet on column 1. A real sum never has `0xFF` in its top byte (max `0xFE`).
- **Director (5 bits)**:
  - Idle at `5'b00000`. When `end_of_kernel` is seen while idle, it loads `{1'b0, down_pass[181:178]}` (the end packet's counter, `01001` for column 1).
  - It then counts up by 1 each cycle: `01001..01111` (7 cycles), `10000..10111` (columns 1–4, 8 cycles), `11000..11111` (columns 5–8, 8 cycles), then wraps to `00000` and stops.
  - A new `end_of_kernel` is ignored while the director is running.
- **Outputs**:
  - `scaler_en = director_reg[4]`, active for 16 cycles.
  - `director_reg[3] == 0` selects `down_pass[191:96]` (columns 1–4); `director_reg[3] == 1` selects `down_pass[95:0]` (columns 5–8).
  - Each 16-cycle pass always runs, even when only columns 1–4 are used.
- **Lane order**: lane `k` takes `mux_out[24*k +: 24]`, so lane 0 holds column 4 (or 8) and lane 3 holds column 1 (or 5). The column order is fixed in control; this module does not reorder.
- **Bus order**: the systolic array puts column 0 at `bus_out[23:0]`, so its columns must be reversed into `down_pass` (column 1 at `[191:168]`).

## Test (`tb/tb_output_stage.v`)

Self-checking, Verilog-2005, 100 MHz clock. Inputs are driven on the falling edge and the outputs are sampled 1 ns after the rising edge. It prints `ALL TESTS PASSED (N checks verified, 0 errors)` or `FAILED with E errors out of N checks`, and dumps `tb_output_stage.vcd`.

**Reference models**: the testbench does not use `model/gold.py`. It has its own functions, `ref_pixel` and `ref_word`, that repeat the arithmetic of `scaler.v` and `shifter.v` (32-bit product, bias `1 << (s-1)` or 0 when `s == 0`, 33-bit sum, shift, clamp). A second function, `spec_pixel`, computes the rule a different way (integer quotient and remainder; the quotient goes up by 1 when `remainder * 2 >= 2^s`), and T7 checks the two against each other and against hard-coded values. The testbench drives `cfg_bias` with a wire computed from `cfg_shift` (`s == 0 ? 0 : 1 << (s-1)`), which is what the controller's `job_bias` register holds during a job. The expected word has the lane order of `output_stage.v`: `pixels[7:0]` is the last column of the selected half (column 4 or 8) and `pixels[31:24]` is the first (column 1 or 5).

**Cycle-accurate check of every pass** (`run_pass`):
1. The cycle after the end marker, `pix_valid == 0` (director loaded).
2. During the countdown (`16 - init_val` cycles), `pix_valid == 0`.
3. During the 16 active frames, frames 0 and 1 give `pix_valid == 0`; frames 2..15 give `pix_valid == 4'b1111` with the word of frame `c-2` (2 cycles scaler + 1 cycle shifter).
4. Drain cycle 0: `pix_valid == 1111` with the word of frame 14.
5. Drain cycle 1: `pix_valid == 1111` with the word of frame 15.
6. Drain cycle 2: `pix_valid == 0`, and `pixels` still holds frame 15.

Frames 0..7 carry the real data on columns 1–4 and decoys on columns 5–8; frames 8..15 do the opposite, so the column selection is checked too.

**Tests**
| Test | What it covers |
|------|----------------|
| T1 | Reset clears `pix_valid` and `pixels`; the idle stage ignores the maximum legal sum `24'hFE0100` on all columns; headers with `valid=1, end=0` or `valid=0, end=1` on column 1 do not start the director |
| T2 | `M=77, s=9`, `init_val=9`: rounding with the bias (`acc=10 -> 2`, `acc=100 -> 15`), the largest value before saturation (`1693 -> 255`), saturation (`1700 -> 255`, `4000 -> 255`), decoy columns not leaking through the mux, and a spurious end marker injected on column 1 at frame 10 that must be ignored |
| T3 | `s=0` (bias must be 0): `M=1` (pass-through, clamp at 256 and `0xFE0100`) with `init_val=9`, and `M=3` (`85*3=255`, `86*3=258 -> 255`) with `init_val=12` |
| T4 | `s=31, M=255`, `init_val=1`: extreme sums (`0xFE0100`, `0xFFFFFF`, `0x800000`, ...) checking that the 33-bit sum does not overflow |
| T5 | Back-to-back passes with no bubble: `init_val=15`, a second end marker on the first drain cycle of pass A, so pass A's frame-14 word still exits while pass B loads (pass A's last word follows on the next cycle, and pass B's first valid word comes 2 frames later), then pass B is checked in full (`M=64, s=8`) |
| T6 | 10 random passes: random `init_val` 1..15, `M` 1..255, `s` 0..31, random legal sums `0..24'hFE0100`, with the spurious end marker injected in each pass |
| T7 | Exact `.5` ties must round up. 10 hard-coded values (for example `6*3/4 = 4.5 -> 5`, `1/2 -> 1`, `511/2 = 255.5 -> 255` after clamping, ties at `s=29` and `s=31`) are checked against both models. Then 4 full passes (`M=3 s=2`, `M=1 s=1`, `M=128 s=31`, `M=128 s=29`) with ties and values just below or above a tie in every column; for these, `ref_pixel` and `spec_pixel` are also checked to agree |

**Not covered by this testbench**
- `init_val = 0`, and a marker with a tag other than `8'hFF`.
- Changing `cfg_scale` / `cfg_shift` / `cfg_bias` during a pass (they are held stable in every test).
- Reset in the middle of a pass.
- Output-stream handshake and `out_ready` stalls; those belong to the output side.

**Scaler unit test (`tb/tb_scaler.v`)**: self-checking, 200 jobs. Checks that `s1_scaled` and `shifter_en` appear exactly 2 cycles after `acc_in` and `en`, with value `acc * M + bias`; covers `s=0`, `s=31`, `M=255`, `acc=0xFFFFFF`, 16 back-to-back enables, junk on `acc_in` while `en=0`, and `cfg_scale` / `cfg_shift` changing after the job starts (the bias is held in `cfg_bias`). It prints `[tb_scaler] N results checked, E errors -> PASS/FAIL`.

**Run command:**
```bash
iverilog -g2005 -s tb_output_stage -o tb_out.vvp rtl/mux_director.v rtl/scaler.v rtl/shifter.v rtl/output_stage.v tb/tb_output_stage.v
vvp -n tb_out.vvp
rm -f tb_out.vvp tb_output_stage.vcd

iverilog -g2005 -s tb_scaler -o tb_scaler.vvp rtl/scaler.v tb/tb_scaler.v
vvp -n tb_scaler.vvp
rm -f tb_scaler.vvp
```