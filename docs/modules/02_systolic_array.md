# 02 — Systolic Array (`rtl/systolic_array.v`)

- **Role**: $8 \times 8 = 64$ `pe` instances arranged in a 2D systolic grid.
- **Status**: Implemented & Verified (`tb/tb_systolic_array.v`)

## Ports

| Port | Dir. | Width | Meaning |
|------|------|-------|---------|
| `clk` | in | 1 | Clock |
| `rst_n` | in | 1 | Asynchronous, active-low reset |
| `pipe_en` | in | 1 | Global pipeline enable, wired to every PE |
| `x_in` | in | 64 | One 8-bit pixel per row: `x_in[8*r +: 8]`, row `r = 0..7` |
| `bus_in` | in | 192 | One 24-bit packet per column: `bus_in[24*c +: 24]`, column `c = 0..7` |
| `bus_out` | out | 192 | One 24-bit bus per column from row 7: `bus_out[24*c +: 24]` |

- Column 0 (the first column) is at the **least significant** end of `bus_in` / `bus_out`.

## Structure

- `pe` cells are placed with nested `generate` loops (`gen_row`, `gen_col`, instance `u_pe`).
- Horizontal wires `x_d[r][0..8]`: `x_d[r][0]` is the left edge input and `x_d[r][c+1]` is the `x_out` of `PE(r,c)`.
- Vertical wires `bus_d[0..8][c]`: `bus_d[0][c]` is the top edge input and `bus_d[r+1][c]` is the `bus_out` of `PE(r,c)`. `bus_d[8][c]` drives `bus_out`.
- Every hop goes through a PE register, so a value moves one PE per cycle.
- The right edge `x_d[r][8]` is not connected to anything. The last column's `x_out` registers have no fanout, so synthesis removes them; no RTL change is needed.
- The file contains only the grid. The skew and the kernel gates below are **not** in this module; they belong to the logic that drives `x_in` and `bus_in`.

## Key Design Details (feeder contract)

- **Horizontal Pixel Skew**: Row `r` (`0..7`) receives pixels staggered by `r` cycles from the left feeders.
- **Vertical Kernel Skew**: Column `c` (`0..7`) receives 24-bit kernel packets staggered by `2*c` cycles from the top kernel gates.
- **Gate `counter` Seeds** (on `end == 1`):
  - Columns 1, 5 (`c = 0, 4`): `counter = 1`
  - Columns 2, 6 (`c = 1, 5`): `counter = 3`
  - Columns 3, 7 (`c = 2, 6`): `counter = 5`
  - Columns 4, 8 (`c = 3, 7`): `counter = 7`
- **Self-Timed Drain**: Columns `0..3` reach `director == 1111` simultaneously and drain 1 row/cycle out the bottom; 8 cycles later, columns `4..7` reach `1111` and drain right behind them.
- **End packet at the bottom**: the end packet leaves row 7 with its counter increased by one per row, so it exits as `seed + 8`. For column 0 this is `1 + 8 = 9 = 4'b1001`, the value that `mux_director` loads (`01001`) when it detects the end packet on column 1.
- **Column order toward the output stage**: `mux_director` expects column 1 at `down_pass[191:168]`, while this module puts column 0 at `bus_out[23:0]`. The columns must be reversed between the two, in the control or top level.

## Test (`tb/tb_systolic_array.v`)

```bash
iverilog -g2005 -s tb_systolic_array -o tb_sa.vvp rtl/pe.v rtl/systolic_array.v tb/tb_systolic_array.v
vvp -n tb_sa.vvp
rm -f tb_sa.vvp
```