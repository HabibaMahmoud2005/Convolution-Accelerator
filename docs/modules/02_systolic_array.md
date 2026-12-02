# 02 — Systolic Array (`rtl/systolic_array.v`)

- **Role**: $8 \times 8 = 64$ `pe` instances arranged in a 2D systolic grid.
- **Status**: Implemented & Verified (`tb/tb_systolic_array.v`)

## Key Design Details

- **Horizontal Pixel Skew**: Row `r` (`0..7`) receives pixels staggered by `r` cycles from the left feeders.
- **Vertical Kernel Skew**: Column `c` (`0..7`) receives 24-bit kernel packets staggered by `2*c` cycles from the top kernel gates.
- **Gate `counter` Seeds** (on `end == 1`):
  - Columns 1, 5 (`c = 0, 4`): `counter = 1`
  - Columns 2, 6 (`c = 1, 5`): `counter = 3`
  - Columns 3, 7 (`c = 2, 6`): `counter = 5`
  - Columns 4, 8 (`c = 3, 7`): `counter = 7`
- **Self-Timed Drain**: Columns `0..3` reach `director == 1111` simultaneously and drain 1 row/cycle out the bottom; 8 cycles later, columns `4..7` reach `1111` and drain right behind them.

## Planned Test (`tb/tb_systolic_array.v`)

```bash
iverilog -g2005 -s tb_systolic_array -o tb_sa.vvp rtl/pe.v rtl/systolic_array.v tb/tb_systolic_array.v
vvp -n tb_sa.vvp
rm -f tb_sa.vvp
```
