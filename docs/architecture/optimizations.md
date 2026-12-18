# Optimizations Catalog — `conv_accel`

This document records every architectural, timing, and circuit-level optimization applied to `conv_accel` beyond the original baseline (`final/` signoff at `24.0 ns`, `35,134` public cycles, `25,775` reference `p6` cycles), explaining the problem, exact RTL mechanism, hardware cost, and measured impact.

---

## 1. Master Summary Table

| # | Optimization | Target | Scope | Primary Benefit | Files Modified |
| :-: | :--- | :--- | :---: | :--- | :--- |
| **O1** | **Pass Overlap (`GAP_END = 10`)** | Cycles | Base + Ovl | −8.3% `p6` cycles (−23.2% on $K=3$), up to 2 passes in flight | `controller.v`, `conv_accel.v` |
| **O2** | **Early Phase 3 ($N > 32$)** | Cycles | Base + Ovl | Overlaps Unit 0 compute with Unit 1 load (−512 cyc/job at $N=64$) | `controller.v`, `input_loader.v`, `image_sram.v` |
| **O3** | **Zero-Bubble Pass Scheduling** | Cycles | Base + Ovl | Single `RS_RUN` state + `ir_pipe_busy`/`kf_col0_busy` early release | `controller.v`, `image_reader.v`, `kernel_feeder.v` |
| **O4** | **Bottom-Row Aggregation** | Cycles | Base + Ovl | Packs thin bottom tiles (`last_sz ≤ 4`) across 8 PE rows (−2,000+ cyc on `p6`) | `controller.v`, `image_reader.v`, `conv_accel.v` |
| **O5** | **2-Stage Scaler + Precomputed `job_bias`** | Clock ($T_{\text{clk}}$) | Base + Ovl | Breaks #1 baseline critical path (`23.1 ns`) into mult + prefix add | `scaler.v`, `controller.v`, `output_stage.v` |
| **O6** | **Precomputed `input_loader` Constants** | Clock ($T_{\text{clk}}$) | Base + Ovl | Removes 7-bit `(N - col)` subtractor from `in_ready` (`22.7 ns` path) | `input_loader.v` |
| **O7** | **100% Registered SRAM Read Interfaces** | Clock ($T_{\text{clk}}$) | Base + Ovl | Eliminates combinational `pop_next`/`issue` → SRAM `csb`/`addr` paths (`19.2 ns`) | `kernel_feeder.v`, `output_streamer.v`, `image_reader.v` |
| **O8** | **Dadda Carry-Save Trees + Kogge-Stone Adders** | Clock + Power | Base + Ovl | Fuses `acc + x*w` in 4 CSA stages + 1 KS24 (zero extra PE FFs) | `fast_arith.v`, `pe.v`, `scaler.v` |
| **O9** | **Operand Isolation + Depth-1 ICG Clock Gating** | Power | Base + Ovl | Mutes idle MAC/scaler inputs & gates idle FFs/SRAMs via `dlclkp_4` | `clk_gate.v`, `pe.v`, `scaler.v`, `shifter.v`, `row_feeder.v`, `kernel_feeder.v`, `*_sram.v` |
| **O10** | **Multi-Job Overlap (`+define+OVERLAPPED`)** | Batch Cycles | Bonus (`OVERLAPPED`) | Preloads next job into freed image unit & 2nd kernel bank before `done` | `controller.v`, `input_loader.v`, `kernel_feeder.v`, `image_reader.v` |

---

## 2. Cycle-Reduction Optimizations (O1–O4)

### O1. Pass Overlap (`GAP_END = 10`, `GAP_SHORT = 14`)
- **Baseline bottleneck**: The original controller waited until all 16 `pix_valid` cycles of pass $p$ had been written to `output_sram` ($\approx ml + 39$ cycles after `start_pass`) before starting pass $p+1$.
- **Mechanism**:
  - `conv_accel.v` taps column 0's end packet directly from `w_in`: `k_end0 = (w_in[23:16] == 8'hFF) && w_in[15] && w_in[14]`.
  - `controller.v` tracks `since_end` (cycles since `k_end0`, minus 1) and allows `inflight <= 2` passes simultaneously using separate issue counters `(br, bc)` and write counters `(wbr, wbc, pv)`.
  - **Exact safety bound**: `PE(0,0)` drains at $E + 15$ (columns 4–7 at $E + 23$). A new pass started at $s' = E + 12$ (`since_end >= GAP_END = 10`) delivers its first weight to `PE(r, c)` at $s' + 4 + r + 2c$, strictly 1 cycle after every PE finishes draining. For ultra-short next passes ($K = 2, \text{sc} \le 3$, $ml' = 5$), `GAP_SHORT = 14` guards `mux_director`.
  - Verified by sweeping `GAP_END` with `tb_top_monitor.v`: `GAP_END = 9` produced 48 PE overlap errors; `GAP_END = 10` produced **0 errors** across all 84+ jobs.
- **Measured gain (isolated)**: Reference `p6` dropped from `25,775` → `23,628` cycles (**−8.3%**; **−23.2%** on $K=3$), for only +14 FFs and +97 generic cells.

### O2. Early Phase 3 ($N > 32$ Load/Compute Overlap)
- **Baseline bottleneck**: For $N = 64$, the accelerator waited all `1,024` image words (~1,089 cycles with kernel) before starting the first compute pass.
- **Mechanism**:
  - `input_loader.v` pulses `first_unit_done` the cycle row `31` finishes writing to Unit 0 (or on `load_done` if $N \le 32$).
  - `image_sram.v` splits Port 0 write priority per macro (`rd0_u0 = !wr_u0 && rd0_en && !rd0_unit`), allowing `image_reader` to read Unit 0 concurrently while `input_loader` writes Unit 1!
  - `controller.v` computes `tile_max_row = pass_R0 + tile_vrows + job_K - 2` and sets `data_ready = (tile_max_row >= 32) ? run_u1_ready : run_u0_ready`.
- **Measured gain**: Saves up to **~512 cycles per $N=64$ job** (~1,024 cycles on `p6`) with negligible control logic.

### O3. Zero-Bubble Pass Transitions (`ir_pipe_busy` & `kf_col0_busy`)
- **Baseline bottleneck**: The controller waited for `ir_busy == 0` and `kf_busy == 0` (the entire tail of lane 7 and column 7) plus an FSM state transition bubble before issuing the next `start_pass`.
- **Mechanism**:
  - `image_reader.v` exposes `pipe_busy = run || (|rdw_d[6:1])` and tags `act_d` stages with `pass_id` (`rows_prev` vs. `rows_q`) so the next pass can enter lane 0 while the previous pass's `shift_en` tail drains out of lanes `6..7`.
  - `kernel_feeder.v` runs its `st_pipe0/1` and `w_pipe0/1` skew chain unconditionally and exposes `col0_busy`, allowing the next pass to start as soon as column 0 is free rather than waiting 14 cycles for column 7.

### O4. Bottom-Row Aggregation (`pass_agg_h`)
- **Baseline bottleneck**: When $S \bmod 8 \in \{1, 2, 3, 4\}$ (e.g., `p6` job 1: $N=64, K=16 \implies S=49$, `last_sz = 1`), the bottom tile row ran up to 7 separate passes using only 1–4 of the 8 PE rows (50%–87.5% idle array!).
- **Mechanism**:
  - For `br == nb_m1`, `bc < nb_m1`, and `last_sz <= 4`, `controller.v` packs up to `agg_max = {8, 4, 2, 2}` horizontal full-width tiles (`last_sz = 1, 2, 3, 4`) into a single pass across all 8 PE rows (leaving the bottom-right corner tile `bc == nb_m1` unaggregated so all aggregated tiles share width `sc = 8`).
  - Both `image_reader.v` (read address) and `controller.v` (output SRAM write address) apply the identical combinational `map_lane(lane, agg_h) -> {grp, sub_row}` decoder so each PE lane fetches from `R0 + sub_row + i`, `C0/4 + 2*grp + q/4` and writes back to `{wbr[0], sub_row}`, `{wbc + grp, pv[3]}`.
- **Measured gain**: On `p6` job 1 ($S = 49$, `last_sz = 1`), collapses 6 full-width bottom passes into **1 pass**, saving **~1,950+ cycles** in a single job!

---

## 3. Clock-Period Optimizations (O5–O8)

Baseline static timing analysis revealed the exact critical-path hierarchy:
1. `scaler.v` (`23.1 ns`): `acc * M` + `1 << (s-1)` + 33-bit add in 1 cycle.
2. `input_loader.v` (`22.7 ns`): 7-bit `img_N - cur_col` subtractor feeding `in_ready` and byte-masking muxes.
3. `kernel_feeder.v` / `output_streamer.v` (`19.2 ns`): combinational control feeding SRAM `csb`/`addr` pins.
4. `pe.v` (`18.2 ns`): 8×8 multiply + 24-bit accumulate in 1 cycle.
5. OpenRAM SRAM macro ceiling (`~15–16 ns` worst-case / faster at typical corner).

### O5. 2-Stage Scaler + Precomputed `job_bias`
- `controller.v` computes `job_bias = (s == 0) ? 31'd0 : (31'd1 << (s - 1))` **once on job accept** (31 FFs shared across all 4 lanes).
- `scaler.v` splits scaling into 2 registered stages: Stage 1 registers `prod_r <= dadda_mul_24x8(acc_in, cfg_scale)` (32 FFs/lane); Stage 2 registers `s1_scaled <= kogge_stone_32(prod_r, {1'b0, cfg_bias})` (33 FFs/lane).
- Latency increases by just **1 cycle per job** (throughput stays 16 back-to-back cycles/pass), breaking the `23.1 ns` critical path.

### O6. Precomputed `input_loader` Constants
- On `start_load`, `input_loader.v` precomputes and latches `img_N_m1`, `row_words_m1 = cfg_n_m1[5:2]`, `last_need = cfg_n_m1[1:0] + 1`, `last_bmask`, and `k_words_m1` (via a 15-entry LUT avoiding a 5×5 multiplier), and registers `row_last_q` / `last_row_q`.
- Removes the 7-bit subtractor completely from `in_ready`, `is_flush`, and `cons_word` / `flush_word`.

### O7. 100% Registered SRAM Read Interfaces
- `kernel_feeder.v`: Uses a 1-word prefetch buffer (`kbuf` + `kbuf_v`) so `k_rd_en` and `k_rd_addr` drive `kernel_sram` directly from flip-flops (eliminating `kernel_gate.pop_next -> csb1`).
- `output_streamer.v`: Registers `rd_en`, `rd_row`, and `rd_word` directly into `output_sram` and deepens the output FIFO from 3 to **4 entries** to sustain 1-word/cycle throughput across the 2-stage SRAM read pipeline (`st0` + `st1`).
- `image_reader.v`: All `rd0_*` / `rd1_*` outputs are already registered straight from flip-flops.

### O8. Custom Dadda Carry-Save Trees & Kogge-Stone Prefix Adders (`rtl/fast_arith.v`)
- **`dadda_mac_8x8_24` (inside all 64 PEs)**: Fuses the 8 partial products of `x_in * k_weight` together with the 24-bit `acc` into a single **9-row, 4-stage 3:2 CSA reduction tree** (`9 → 6 → 4 → 3 → 2`), followed by **one** 24-bit 5-level **Kogge-Stone parallel-prefix adder** (`kogge_stone_24`). Eliminates the carry-propagate delay between multiply and accumulate with **zero extra pipeline flip-flops** (avoiding +1,024 PE pipeline FFs).
- **`dadda_mul_24x8` + `kogge_stone_32` (inside all 4 scalers)**: Reduces 8 partial products (`8 → 6 → 4 → 3 → 2`) in 4 CSA stages + `kogge_stone_32` in Stage 1, and adds `cfg_bias` with `kogge_stone_32` in Stage 2.

---

## 4. Power Optimizations (O9)

Baseline power (`30.81 mW`) was dominated by Flip-Flops (32%), SRAMs (29%), and Clock network (27%).

### O9a. Operand Isolation
- `pe.v`: Gates `mul_x`, `mul_w`, and `mac_acc` to `0` whenever `k_valid == 0`, eliminating combinational switching inside all 64 Dadda CSA trees during kernel gaps (`L - K`), drain waits, and inactive rows/columns.
- `scaler.v`: Gates both Stage 1 (`mul_a`, `mul_b`) and Stage 2 (`add_a`, `add_b`) inputs to `0` when `en == 0` / `en_s1 == 0`.

### O9b. Depth-1 Integrated Clock Gating (`rtl/clk_gate.v` → `sky130_fd_sc_hd__dlclkp_4`)
Every ICG sits at **depth 1** (zero nested clock gates, ensuring clean CTS skew and hold closure):
- `pe.v`: Two parallel ICGs per PE — `u_reg_cg` gates `x_out`, `bus_out`, `director` (36 FFs) on `pipe_en` (`array_clk_en`); `u_acc_cg` gates `acc` (24 FFs) on `pipe_en && (k_valid || drain_now)`.
- `row_feeder.v`: Per-lane ICG on `hit0 || hit1 || shift_en[g]` (8 × 32 FFs).
- `kernel_feeder.v`: Module-level ICG on `start_pass || busy` (~347 FFs across `kernel_feeder` + 8× `kernel_gate`).
- `scaler.v` & `shifter.v`: Data-register ICGs (`prod_r`, `s1_scaled`, `pixel`) while control enable FFs stay on ungated `clk`.
- `kernel_sram.v`, `image_sram.v`, `output_sram.v`: Per-port ICGs (`clk0_g`, `clk1_g`) synchronized with active-low `csb0`/`csb1` so idle SRAM ports (e.g., Unit 1 when $N \le 32$) receive zero clock toggles.

---

## 5. Cumulative Cycle Progress (Measured RTL Simulation)

| Benchmark (`N, K`) | Baseline (`final/` run) | + Option 1 Only | Current Base RTL (O1–O9) | Total Cycle Reduction |
| :--- | ---: | ---: | ---: | :---: |
| `p1` (`16, 3`) | `339` | `280` | **`272`** | **−19.8%** |
| `p2` (`20, 4`) | `744` | `584` | **`507`** | **−31.9%** |
| `p3` (`32, 13`) | `2,798` | `2,638` | **`2,348`** | **−16.1%** |
| `p4` (3 jobs) | `4,357` | `3,768` | **`3,239`** | **−25.7%** |
| `p5` (`24, 5`, stalls) | `1,121` | `1,093` | **`1,086`** | **−3.1%** |
| `p6` Job 0 (`64, 3`) | `5,223` | `4,012` | **`3,264`** | **−37.5%** |
| `p6` Job 1 (`64, 16`) | `20,552` | `19,616` | **`16,983`** | **−17.4%** |
| **Ref Workload (`p6` total)** | **`25,775`** | **`23,628`** | **`20,247`** | **−21.4%** |
| **All Public (9 jobs)** | **`35,134`** | **`31,991`** | **`27,699`** | **−21.2%** |
