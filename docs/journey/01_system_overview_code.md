# Stage 01 — System Overview (Code Walkthrough)

**Files covered**: `rtl/conv_accel.v`, `rtl/files.f`, `rtl/files_overlapped.f`

---

## 1. Top-Level Module Anatomy (`rtl/conv_accel.v`)

`conv_accel.v` is a **thin structural integration wrapper** containing only the top-level submodule wiring, `hold_delay` input/reset delay cells (`u_hold_dly`, `u_rst_dly`, `u_rst_root`), the 5-bit self-clearing `array_drain_cnt` clock-enable counter, the combinational `k_end0` tap, and the column-order wire reversal `gen_rev`. Keeping the top module cleanly structured simplifies protocol monitoring (`tb_top_monitor.v`) and Base vs. Overlapped switching.

### Exact Submodule Instances

| Instance | Module | Role |
| :--- | :--- | :--- |
| `u_ctrl` | `controller` | Master job FSM, pass scheduler, output write address generator, bias precompute |
| `u_loader` | `input_loader` | Streaming input unpacker & row aligner |
| `u_ksram` | `kernel_sram` | 1 KB OpenRAM wrapper (`256 × 32`) |
| `u_isram` | `image_sram` | 4 KB OpenRAM wrapper (`2 × 512 × 32`, Units 0 & 1) |
| `u_ireader` | `image_reader` | Fixed dual-port image read scheduler & `pass_gap` calculator |
| `u_rfeeder` | `row_feeder` | 8 × 32-bit per-row pixel shift registers driving `x_in[63:0]` |
| `u_kfeeder` | `kernel_feeder` | 1-word prefetch + 2-cycle/col skew chain + `8 × kernel_gate` driving `w_in[191:0]` |
| `u_array` | `systolic_array` | 8×8 grid of `pe` cells (`64` instances) |
| `u_ostage` | `output_stage` | `mux_director` + `4 × scaler` + `4 × shifter` |
| `u_osram` | `output_sram` | 1 KB ping-pong OpenRAM wrapper (`256 × 32`) |
| `u_ostream` | `output_streamer` | Registered-read output repacker with `st2_data` capture flop & 5-entry FIFO |

---

## 2. Two Crucial Structural Glue Lines in `conv_accel.v`

### 2.1 Column-0 End-Packet Tap (`k_end0`, line 136)
```verilog
// Column-0 end packet {FF, valid=1, end=1, ...}: the last weight of a pass enters the array
assign k_end0 = (w_in[23:16] == 8'hFF) && w_in[15] && w_in[14];
```
- **Why here?** `controller.v` needs to know the exact cycle $E$ when the last weight of column 0 enters the systolic array so it can count `since_end` for **Option 1 Pass Overlap** (`since_end >= GAP_END = 10`). Tapping `w_in[23:0]` directly at top level avoids adding redundant output ports to `kernel_feeder`.

### 2.2 Column-Order Reversal (`gen_rev`, lines 154–160)
```verilog
// bus_out has array column 0 in [23:0]; output_stage expects column 0 (its col 1) in [191:168]
wire [191:0] down_pass;
genvar c;
generate
  for (c = 0; c < 8; c = c + 1) begin : gen_rev
    assign down_pass[24*(7-c) +: 24] = bus_out[24*c +: 24];
  end
endgenerate
```
- **Why this matters**: `systolic_array` packs column `0` in LSBs `[23:0]` and column `7` in MSBs `[191:168]`. Subteam 2's `output_stage` expects column `0` (called "col 1" in `mux_director`) in MSBs `[191:168]` and column `7` in LSBs `[23:0]`. Later, `output_sram.v` reverses the 4 output lanes (`lane 3 -> byte 0 ... lane 0 -> byte 3`) so pixel column `4*word + 0` lands in bits `[7:0]` as required by the spec! Zero gates — pure wiring!

---

## 3. Inter-Block Control & Handshake Map

| Signal(s) | Producer → Consumer | Meaning |
| :--- | :--- | :--- |
| `start_load`, `load_base_unit`, `load_k_bank`, `allow_second_unit` | `u_ctrl` → `u_loader` | Starts loading on exact `accept` edge (`start && ready`) so `u_loader` latches `cfg_*` directly |
| `first_unit_done`, `load_done` | `u_loader` → `u_ctrl` | Enables Early Phase 3 (Unit 0 ready) and full-image readiness (Unit 1 ready) |
| `start_pass`, `pass_R0/C0/rows/cols/agg_h`, `job_K`, `pass_base_unit/k_bank` | `u_ctrl` → `u_ireader`, `u_kfeeder` | Launches one tile pass in exact cycle lockstep |
| `pass_gap` (`L - K`) | `u_ireader` → `u_kfeeder` | Combinational idle-gap width latched by `u_kfeeder` on `start_pass` |
| `array_clk_en` / `array_drain_cnt` | `u_ctrl` / top → `u_array.pipe_en` | Self-clearing 5-bit counter reloaded to `5'd31` on `start_pass || kf_busy`; drives PE row ICGs |
| `ir_busy`, `ir_pipe_busy`, `kf_col0_busy`, `k_end0` | Feeders → `u_ctrl` | Governs zero-bubble pass overlap and safe SRAM unit release |
| `job_M`, `job_s`, `job_bias` | `u_ctrl` → `u_ostage` | Stable per-job scaling configuration (precomputed 31-bit bias) |
| `pix_valid[0]`, `pixels[31:0]` | `u_ostage` → `u_ctrl`, `u_osram` | Drives 16 back-to-back output write cycles per pass |
| `blk_push`, `blk_done`, `last_sent` | `u_ctrl` ↔ `u_ostream` | Ping-pong output SRAM half handoff and exact 1-cycle `done` trigger |

---

## 4. Base vs. Overlapped Compile Lists

- **`rtl/files.f`** (Base): Lists all 20 RTL files in bottom-up compile order (`clk_gate.v`, `fast_arith.v`, `hold_delay.v`, ..., `controller.v`, `conv_accel.v`) with **no** `+define+OVERLAPPED` and **no** PDK macro files.
- **`rtl/files_overlapped.f`** (Bonus): Identical 20 files prefixed by `+define+OVERLAPPED`.
