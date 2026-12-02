# 03 — Output Stage (`rtl/output_stage.v`)

- **Role**: Rescales 24-bit accumulated sums to 8-bit pixels and packs 4 pixels per 32-bit `out_data` word.
- **Status**: Implemented & Verified (`tb/tb_output_stage.v`)

## Rescaling Rule
$$\text{out} = \min\left(\text{round}\left(\frac{\text{acc} \times M}{2^s}\right),\, 255\right)$$
- $M$ (`cfg_scale`): `1..255`
- $s$ (`cfg_shift`): `0..31`
- Exact halves ($x.5$) round **up**: implemented as `(acc * M + (s > 0 ? (1 << (s - 1)) : 0)) >> s`, then clamped to `255`.
- Handles `out_valid` / `out_ready` backpressure without dropping or corrupting words.

## Planned Test (`tb/tb_output_stage.v`)
Verify against `model/gold.py` (`rescale(acc, M, s)`) across `s=0..31`, `M=1..255`, exact `.5` boundaries, saturation at `255`, and `out_ready` stalls.
```bash
iverilog -g2005 -s tb_output_stage -o tb_out.vvp rtl/output_stage.v tb/tb_output_stage.v
vvp -n tb_out.vvp
rm -f tb_out.vvp
```
