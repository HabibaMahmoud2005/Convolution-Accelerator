# Stage 03 — Systolic Core & Arithmetic (Code Walkthrough)

**Files covered**: `rtl/pe.v`, `rtl/systolic_array.v`, `rtl/fast_arith.v`, `rtl/clk_gate.v`

---

## 1. `rtl/pe.v` — Processing Element (60 Flip-Flops per PE)

### Bus Decoding (lines 33–44)
```verilog
wire [7:0] bus_tag    = bus_in[23:16];
wire       bus_valid  = bus_in[15];
wire       bus_end    = bus_in[14];
wire [3:0] bus_cnt    = bus_in[13:10];
wire [7:0] bus_weight = bus_in[7:0];

wire is_kernel = (bus_tag == 8'hFF);
wire k_valid   = is_kernel && bus_valid;
wire k_end     = is_kernel && bus_end;
```
- Notice how drained sums from PEs above have `bus_tag != 8'hFF`, so `is_kernel = 0` and `k_valid = 0` — meaning a drained sum passing through a PE below simply forwards untouched (`bus_out <= bus_in`) without perturbing `acc` or `director`!

### Operand Isolation & Fused MAC (lines 52–62)
```verilog
wire [7:0]  mul_x   = k_valid ? x_in     : 8'd0;
wire [7:0]  mul_w   = k_valid ? k_weight : 8'd0;
wire [23:0] mac_acc = k_valid ? acc      : 24'd0;
dadda_mac_8x8_24 u_mac (.a(mul_x), .b(mul_w), .acc(mac_acc), .res(mac_res));
```

### Dual Parallel Depth-1 ICGs & Registers (lines 65–112)
- `u_reg_cg`: gates `clk` with `pipe_en` → `reg_clk` (clocks `x_out[7:0]`, `bus_out[23:0]`, `director[3:0]` = 36 FFs).
- `u_acc_cg`: gates `clk` with `pipe_en && (k_valid || drain_now)` → `acc_clk` (clocks `acc[23:0]` = 24 FFs).
- **Why parallel instead of nested?** Driving both ICGs directly from root `clk` keeps clock-tree depth at 1 so OpenROAD CTS balances skew cleanly across all 64 PEs with zero hold issues.
- **Priority inside `reg_clk` block**:
  1. If `drain_now` (`director == 4'b1111`): `director <= 0`, `bus_out <= acc`, and (on `acc_clk`) `acc <= 0`.
  2. Else if `director != 0`: `director <= director + 1`, `bus_out <= bus_in` (forwards sums/idle packets downward while waiting to drain).
  3. Else if `k_valid && k_end`: `director <= bus_cnt` (arms countdown) and forwards end packet with `bus_cnt + 1` (`{bus_tag, bus_valid, bus_end, (k_dir_init + 4'd1), bus_spare, bus_weight}`).
  4. Else: `bus_out <= bus_in`.

---

## 2. `rtl/systolic_array.v` — 8×8 Mesh Generator

- Declares 2D interconnect arrays `wire [7:0] x_d [0:7][0:8]` and `wire [23:0] bus_d [0:8][0:7]`.
- Connects `x_in[8*r +: 8]` to left edge `x_d[r][0]`, `bus_in[24*c +: 24]` to top edge `bus_d[0][c]`, and bottom edge `bus_d[8][c]` to `bus_out[24*c +: 24]`.
- Instantiates 8 per-row shared `u_row_cg` ICG cells and `gen_row[r].gen_col[c].u_pe` (`64` identical PEs with `#(.EXT_REG_CLK(1))`). Right-edge `x_d[r][8]` is left unconnected (unused pixels exit the right edge cleanly).

---

## 3. `rtl/fast_arith.v` — Structural CSA Trees & Prefix Adders

Contains purely combinational, vectorized Verilog-2005 modules (vectorized bitwise equations synthesize to the exact same FA/HA/prefix gates as bit-level generate loops while simulating ~30× faster in Icarus `vvp`):
- **`csa #(.W(W))`**: `W`-bit 3:2 full-adder array (`s = a ^ b ^ c`, `cout = (a & b) | ((a ^ b) & c)`). Constant-0 shifted partial-product bits fold automatically into half adders or wires during Yosys optimization.
- **`brent_kung_24`** & **32-bit Brent-Kung (`kogge_stone_32`)**: Up-sweep / down-sweep parallel-prefix networks with 3.1× fewer prefix operators than Kogge-Stone (`55` vs. `170` in 24-bit), minimizing area and routing congestion across 64 PEs while maintaining $O(\log_2 W)$ carry depth. `kogge_stone_32` also exposes `cout` for the 33-bit scaler sum!
- **`dadda_mac_8x8_24`**: Reduces 8 partial products (`p0..p7`) + `acc` (9 rows) through 4 CSA stages (`9→6→4→3→2`) into `brent_kung_24`.
- **`dadda_mul_24x8`**: Reduces 8 partial products of a 24×8 multiply (8 rows) through 4 CSA stages (`8→6→4→3→2`) into `kogge_stone_32` (used by `scaler.v`).

---

## 4. `rtl/clk_gate.v` — Glitch-Free ICG Wrapper

```verilog
`ifdef SYNTHESIS
  sky130_fd_sc_hd__dlclkp_4 u_icg (.CLK(clk), .GATE(en), .GCLK(gclk));
`else
  reg en_latched;
  always @(clk or en) if (!clk) en_latched <= en;
  assign gclk = clk & en_latched;
`endif
```
- **Why negative-level latch?** Latching `en` while `clk == 0` guarantees `en_latched` is completely stable while `clk == 1`, preventing glitches on `gclk` when `en` transitions after a rising edge.
- **Synthesis vs. Simulation**: Under Yosys/LibreLane (`SYNTHESIS` defined), maps directly to the Sky130 drive-4 integrated clock-gating cell `sky130_fd_sc_hd__dlclkp_4`; in RTL simulation, runs an exact behavioral equivalent.
