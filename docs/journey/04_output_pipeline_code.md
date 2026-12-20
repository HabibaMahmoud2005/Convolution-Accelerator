# Stage 04 — Output Pipeline & Streamer (Code Walkthrough)

**Files covered**: `rtl/mux_director.v`, `rtl/scaler.v`, `rtl/shifter.v`, `rtl/output_stage.v`, `rtl/output_sram.v`, `rtl/output_streamer.v`

---

## 1. `rtl/mux_director.v` — 5-Bit Self-Timed Demux

```verilog
wire end_of_kernel = (down_pass[191:184] == 8'b11111111) && down_pass[183] && down_pass[182];
assign scaler_en   = director_reg[4];
assign mux_out     = director_reg[3] ? down_pass[95:0] : down_pass[191:96];
```
- Only **5 flip-flops** (`director_reg[4:0]`) and **0 cycles** of mux latency!
- When `end_of_kernel && director_reg == 0`, loads `{1'b0, down_pass[181:178]}` (`01001`). Every subsequent cycle increments by 1 until `11111` wraps to `00000`.
- Monitor invariant (`tb_top_monitor.v` rule 7): asserts `end_of_kernel` NEVER arrives while `director_reg != 0` (guaranteed by `GAP_END = 10` and `GAP_SHORT = 14`).

---

## 2. `rtl/scaler.v` & `rtl/shifter.v` — 3-Cycle Quantization Pipeline

### `scaler.v` (2 Registered Stages per Lane)
- **Stage 1 (Multiply)**:
  - Custom `dadda_mul_24x8` computes 32-bit `prod_w` directly from `acc_in` and `cfg_scale` (redundant operand-isolation AND gates removed since `prod_r` is already ICG clock-gated).
  - Clock-gated via `u_s1_cg` (`en`): `prod_r <= prod_w` (32 FFs).
- **Stage 2 (Add Precomputed Bias)**:
  - Custom 32-bit Brent-Kung adder (`kogge_stone_32`) computes `{add_cout, add_sum}` from `prod_r` and `{1'b0, cfg_bias}` (33 bits!).
  - Clock-gated via `u_s2_cg` (`en_s1`): `s1_scaled <= {add_cout, add_sum}` (33 FFs).
- **Ungated control path**: `en_s1 <= en` and `shifter_en <= en_s1` stay on ungated `clk` so valid pulses always clear cleanly to `0` at the end of a 16-cycle burst.

### `shifter.v` (1 Registered Stage per Lane)
```verilog
wire [32:0] shifted = scaled >> cfg_shift;
wire [7:0]  sat_pix = (|shifted[32:8]) ? 8'b11111111 : shifted[7:0];
```
- Reduction-OR `|shifted[32:8]` detects any value $\ge 256$ in a single fast OR tree and clamps cleanly to `8'hFF` (`255`).
- `pixel[7:0]` is clock-gated by `u_sh_cg` (`en`); `pix_valid` stays on ungated `clk`.

### `output_stage.v`
- Instantiates `u_mux_director`, registers the 96-bit `mux_q` and local per-lane `scale_q` on `mux_clk` (removing `mux_director` and `job_M` fanout from the scaler critical path), and drives `gen_lanes[0..3]` (`4× scaler` + `4× shifter`).
- All 4 lanes receive the exact same `scaler_en_q`, so `pix_valid[3:0]` is always `4'b0000` or `4'b1111` (checked by `tb_top_monitor.v` rule 2).

---

## 3. `rtl/output_sram.v` — 1 KB Ping-Pong SRAM Wrapper

- Reverses lane order (`rev = {wr_pixels[7:0], wr_pixels[15:8], wr_pixels[23:16], wr_pixels[31:24]}`), masks invalid bytes with `wr_byte_en`, and writes `addr0 = {wr_row, wr_word}` (`wmask0 = 4'hF`).
- Port 0 (write) and Port 1 (read) are independently clock-gated by `u_cg0` (`wr_en`) and `u_cg1` (`rd_en`).
- **Important OpenRAM quirk**: `dout1` becomes `X` right after the next clock edge unless captured; `output_streamer` captures `rd_data` on the exact rising edge where `st1_v == 1`.

---

## 4. `rtl/output_streamer.v` — Registered-Read Repacker & 5-Entry FIFO

### Registered Read Pipeline + `st2_data` Capture & Credit Accounting (O7)
To keep `rd_en`, `rd_row`, and `rd_word` 100% registered into `output_sram` AND eliminate all combinational muxes on the falling-edge `u_osram/dout1` half-cycle path without losing throughput or overflowing the FIFO under arbitrary `out_ready` stalls:
- **Stage 0 (`rd_en`, `rd_row`, `rd_word`, `st0_vb`, `st0_last`, `st0_blk_end`)**: Registered SRAM read request.
- **Stage 1 (`st1_v`, `st1_vb`, `st1_last`)**: Tracks returning `rd_data` from `output_sram` 1 cycle later and captures it straight into clock-gated `st2_data` (zero muxes on `rd_data`).
- **Stage 2 (`st2_v`, `st2_vb`, `st2_last`, `st2_data`)**: Full-cycle carry merge, barrel shift, and FIFO push.
- **Credit rule**:
  ```verilog
  wire [3:0] inflight_sum = {1'b0, count} + {3'b000, st2_v} + {3'b000, st1_v} + {3'b000, rd_en};
  wire       credit       = (inflight_sum <= 4'd4);
  wire       issue        = (pend != 2'd0) && !issued_all && credit;
  ```
  Guarantees that all 3 in-flight pipeline stages (`rd_en` + `st1_v` + `st2_v`) plus current `count` + the new issue never exceed the **5-entry** `fifo[0:4]` capacity!
- **Block handoff (`blk_done`)**: `blk_done_r <= rd_en && st0_blk_end` pulses 1 cycle after the last word of an 8-row block is read from `output_sram`, safely releasing that half back to `controller.v` (`freed <= freed + 1`).
- **Stream interface**: `out_valid = (count != 0)`, `out_data = out_valid ? head[31:0] : 32'd0`, `xfer = (count != 0) && out_ready`. Because `fifo[rd_ptr]` never changes until `xfer == 1`, the AXI-Stream stability contract holds under any stall pattern.
