# `conv_accel` — Design Document

**Systolic-Array 2D Convolution Accelerator, RTL to GDS in sky130**

| | |
| :--- | :--- |
| **Course** | CMPG307 — VLSI, Fall 2026 · Computer Engineering Department, Faculty of Engineering, Cairo University |
| **Specification** | [Course project handout](project.pdf) |
| **Technology / Flow** | `sky130A` (`sky130_fd_sc_hd` + `sky130_sram_macros`) · LibreLane 3.0.14 · RTL in Verilog-2005 |
| **Top module** | `conv_accel` ([`rtl/conv_accel.v`](../rtl/conv_accel.v)) |
| **Submitted builds** | **Base** — [`rtl/files.f`](../rtl/files.f), [`config/config.json`](../config/config.json), [`final/`](../final/) <br> **Overlapped (bonus)** — [`rtl/files_overlapped.f`](../rtl/files_overlapped.f), [`config/config_overlapped.json`](../config/config_overlapped.json), [`final_overlapped/`](../final_overlapped/) |
| **Team** | Habiba Mahmoud · Ali Tharwat · Mariam Ramadan · Youssef Afify (see [§7](#7-team-contributions)) |

---

## Contents

1. [Architecture and Design Decisions](#1-architecture-and-design-decisions)
2. [Memory: SRAM Macro Inventory](#2-memory-sram-macro-inventory)
3. [Flip-Flop Inventory by Block](#3-flip-flop-inventory-by-block)
4. [Physical Implementation, `.lib` Fix and Signoff](#4-physical-implementation-lib-fix-and-signoff)
5. [PPA Results of the Submitted Run](#5-ppa-results-of-the-submitted-run)
6. [Bonus: Overlapped Jobs Beside the Base Design](#6-bonus-overlapped-jobs-beside-the-base-design)
7. [Team Contributions](#7-team-contributions)
8. [Verification Summary](#8-verification-summary)
9. [Documentation Map and Reproduction](#9-documentation-map-and-reproduction)

### Requirement checklist (handout, *Submission → Design Document*)

| Required content | Where it is covered |
| :--- | :--- |
| Architecture: dataflow, mapping, tiling, large kernels, memory, controller — each decision with its numbers | [§1](#1-architecture-and-design-decisions) |
| Flip-flop count of each block (from the synthesis report) and what each stores | [§3](#3-flip-flop-inventory-by-block) |
| Macros used and their total capacity | [§2](#2-memory-sram-macro-inventory) |
| Every waived flow check, with reason and evidence | [§4.2](#42-flow-checks-and-waivers) (none waived) |
| The `.lib` side effect (extrapolated slews) | [§4.1](#41-sram-lib-fix-and-its-side-effect) |
| PPA numbers of the submitted run | [§5](#5-ppa-results-of-the-submitted-run) |
| Who did what in the team | [§7](#7-team-contributions) |
| Bonus: overlapped version beside the base (area, power, batch total cycles) | [§6](#6-bonus-overlapped-jobs-beside-the-base-design) |

---

## 1. Architecture and Design Decisions

> **Detailed per-block write-ups:** [Input path](01_input_path.md) · [Output path](02_output_path.md) · [Controller and top](03_controller_and_top.md) · [Feeding the computation](04_feeding_computation.md) · [Compute core](05_compute_core.md) · [Overlapped bonus](06_bonus_overlapped_edits.md) · [Memory subsystem](memory_subsystem.md)

### 1.1 Function

`conv_accel` computes unflipped 2D convolution (stride 1, no padding) of an $N \times N$ image ($N \in [16, 64]$) with a $K \times K$ kernel ($K \in [2, 16]$), both 8-bit unsigned. Each of the $S \times S$ outputs, with $S = N - K + 1 \in [1, 63]$, is rescaled, rounded half-up and saturated:

$$y_{r,c} = \min\!\left(\left\lfloor \frac{\text{acc}_{r,c}\cdot M + 2^{s-1}}{2^{s}} \right\rfloor,\ 255\right),\qquad \text{acc}_{r,c}=\sum_{i=0}^{K-1}\sum_{j=0}^{K-1} I_{r+i,\,c+j}\; W_{i,j}$$

with $M \in [1,255]$ (`cfg_scale`), $s \in [0,31]$ (`cfg_shift`), and the rounding bias equal to $0$ when $s = 0$. This is the rule of the handout (*Output Stage*), verified against the provided gold model.

### 1.2 System dataflow

```
in_data[31:0] ─▶ input_loader ─┬─▶ kernel_sram (1 KB) ─▶ kernel_feeder (8× kernel_gate) ─┐
                               │                                                         ▼
                               └─▶ image_sram (2 KB ring in Base / 4 KB in Overlapped)
                                      ─▶ image_reader + row_feeder ─────────────▶ systolic_array (8×8, output-stationary)
                                                                                         │ bus_out[191:0]
out_data[31:0] ◀─ output_streamer ◀─ output_sram (1 KB) ◀─ output_stage (mux_director + 4× scaler + 4× shifter)
                                         ▲
                                  controller (job FSM, pass scheduler, write/free tracking)
```

| Block | RTL | Document |
| :--- | :--- | :--- |
| Input side and storage | `input_loader`, `kernel_sram`, `image_sram` | [01_input_path.md](01_input_path.md) |
| Operand feeding | `image_reader`, `row_feeder`, `kernel_feeder`, `kernel_gate` | [04_feeding_computation.md](04_feeding_computation.md) |
| Compute core | `pe`, `systolic_array`, `fast_arith`, `clk_gate` | [05_compute_core.md](05_compute_core.md) |
| Output side | `mux_director`, `scaler`, `shifter`, `output_stage`, `output_sram`, `output_streamer` | [02_output_path.md](02_output_path.md) |
| Control and top | `controller`, `conv_accel`, `hold_delay` | [03_controller_and_top.md](03_controller_and_top.md) |

### 1.3 Key decisions and the numbers behind them

#### D1 — Output-stationary 8×8 array

*Files:* [`pe.v`](../rtl/pe.v), [`systolic_array.v`](../rtl/systolic_array.v) · *Detail:* [05_compute_core.md](05_compute_core.md)

- Each of the 64 identical PEs keeps one 24-bit accumulator for the entire $K\times K$ window. The largest possible sum is $16^2 \times 255^2 = 16{,}646{,}400 = \texttt{0xFE0100} < 2^{24}$, so 24 bits are always enough.
- **Result:** **0 bytes** of partial-sum SRAM and no multi-pass accumulation logic outside the array.
- **In-band kernel tagging.** Since `acc[23:16] ≤ 8'hFE`, a top byte of `8'hFF` unambiguously marks a kernel packet on the shared 24-bit vertical bus: `{8'hFF, valid, end, dir_init[3:0], 2'b00, weight[7:0]}`. `kernel_gate` seeds columns 0–7 with `{1,3,5,7,1,3,5,7}`; each PE adds 1 per row hop, arms a 4-bit counter on the end packet and drains itself at `4'b1111` (self-timed drain, no global drain control).
- Every PE talks only to its direct neighbours (one PE per cycle); only edge PEs connect to the outside, as the handout requires.

#### D2 — Word-aligned 32-row ring buffer and arbiter-free dual-port reads

*Files:* [`image_sram.v`](../rtl/image_sram.v), [`image_reader.v`](../rtl/image_reader.v) · *Detail:* [01_input_path.md](01_input_path.md), [04_feeding_computation.md](04_feeding_computation.md)

- An 8-row tile pass needs at most $8 + 16 - 1 = 23$ consecutive image rows (worst case $K = 16$). That fits in **one** 2 KB macro (32 rows × 16-word stride, slot `row % 32`). Dropping the second 2 KB image macro in the Base build **saves 0.2845 mm²** of macro area (total Base SRAM = **4 KB, 3 macros**).
- Each lane streams $L = \lceil(\text{sc}+K-1)/4\rceil\cdot 4$ pixels per row, so lane $r$ requests a word only when $(t - r) \bmod 4 = 0$. **Port A always serves lanes 0–3 and Port B lanes 4–7**: no arbitration, and **0 flip-flop line buffers**.
- Write/read collisions on Port 0 are prevented by a registered grant `img_allow` (§1.5), so the macro never sees a simultaneous read and write.

#### D3 — Stall-free passes with two-pass overlap

*File:* [`controller.v`](../rtl/controller.v) · *Detail:* [03_controller_and_top.md](03_controller_and_top.md)

- A pass `(br, bc)` is issued only if its ping-pong output half `br % 2` has been released by the streamer (`br < freed + 2`). This removes mid-pass stall routing across all 64 PEs.
- The next pass launches `GAP_END = 10` cycles after column 0's end packet (`GAP_SHORT = 14` before a $K=2$, $\text{sc}\le 3$ pass), overlapping array drain with the next tile. A protocol-monitor sweep found `GAP_END = 9` produces **48** PE overlap errors; `10` produces **0**.

#### D4 — Early pass issue and bottom-row tile aggregation

- With the ring buffer, computing starts as soon as the first tile's rows are written (`tile_max_row < rows_written`), overlapping compute with the remaining row loads.
- When the last output tile row has height $\text{last\_sz} \le 4$, up to $\lfloor 8/\text{last\_sz}\rfloor$ adjacent full-width tiles share one pass across all PE rows (`map_lane`). For $N=64$, $K=16$ ($S=49$, $\text{last\_sz}=1$) this collapses 6 narrow passes into 1, saving **≈1,950 cycles**.
- Combined cycle optimizations reduce the reference workload `p6` from **25,775 to 21,206 cycles (−17.7 %)**. The optimization plan and its staging are in [optimizations.md](optimizations.md).

#### D5 — Datapath, clock-tree and power optimizations

*Files:* [`fast_arith.v`](../rtl/fast_arith.v), [`clk_gate.v`](../rtl/clk_gate.v), [`hold_delay.v`](../rtl/hold_delay.v), [`scaler.v`](../rtl/scaler.v), [`output_stage.v`](../rtl/output_stage.v), [`output_streamer.v`](../rtl/output_streamer.v), [`input_loader.v`](../rtl/input_loader.v)

| Area | Change | Measured effect |
| :--- | :--- | :--- |
| Critical-path pipelining | 2-stage `scaler` with controller-precomputed `job_bias`; precomputed `input_loader` row constants; fully registered SRAM interfaces in `kernel_feeder` / `output_streamer`; clock-gated `st2_data` capture FIFO (5 entries); registered `mux_q`, per-lane `scale_q`, `req_q` | Breaks the 23.1 ns (scaler) and 22.7 ns (loader) baseline paths; removes all muxes from the half-cycle `u_osram/dout1` path |
| Arithmetic | Fused 9-row, 4-stage Dadda CSA MAC + 24-bit **Brent-Kung** adder (`dadda_mac_8x8_24`); `dadda_mul_24x8` + 32-bit Brent-Kung adder in the scalers (module `kogge_stone_32`, kept under its old name for testbench compatibility) | Brent-Kung needs 55 prefix operators vs. 170 for Kogge-Stone: **3.1× fewer** prefix gates across 64 PEs, with no extra pipeline FFs |
| Clock gating | Redundant PE/scaler operand-isolation AND trees removed (−2,560+ AND gates); 64 per-PE ICGs merged into **8 per-row ICGs** (`EXT_REG_CLK = 1`); self-clearing 5-bit `array_drain_cnt` gates `pipe_en` | CTS clock roots 153 → 97; **101** `dlclkp_4` ICGs in Base; power **30.81 mW → 11.27 mW (−63.4 %)** |
| Port hold and reset removal | 3-stage `dlygate4sd3_1` (`u_hold_dly`) on the 60 functional inputs; 2-stage `u_rst_dly` and a touchable `buf_4` (`u_rst_root`) on `rst_n` | **0** hold violations in all 9 PVT corners at 9.5 ns (Base) and 11.0 ns (Overlapped) |

### 1.4 Mapping, tiling and large kernels

- **Mapping.** `PE(r, c)` computes `out[R0 + r][C0 + c]`. Lane $r$ of `row_feeder` streams input rows $R_0 + r + i$ ($i = 0\ldots K-1$), $L$ pixels each, starting at column $C_0$. Column $c$ of `kernel_feeder` streams the $K^2$ weights with a $2c$-cycle skew. Pixel $n + c$ and weight $n$ meet in `PE(r, c)` at exactly cycle $s + 4 + n + r + 2c$ for every $(r,c,n)$ — proof in [04_feeding_computation.md §6](04_feeding_computation.md).
- **Tiling.** The $S\times S$ output is split into $\text{nb}\times\text{nb}$ tiles of up to $8\times 8$, $\text{nb}=\lceil S/8\rceil \le 8$, with origin $(8\,\text{br},\,8\,\text{bc})$. Edge tiles have size $\text{sr}\times\text{sc}$ with $\text{sr},\text{sc}=\min(8,\,S-\text{origin})$; unused lanes and columns are gated off. The halo ($K-1$ shared rows/columns between neighbours) is covered by the 32-row ring.
- **Large kernels.** A pass streams all $K^2$ weights in one go, taking $K\cdot L$ cycles. Kernel rows are separated by $L-K$ idle cycles (`24'hFF0000`) so every kernel row aligns on an image-word boundary. A $16\times16$ kernel (256 weights) therefore needs no multi-pass accumulation, because the accumulator is stationary in the PE (D1).
- **Row aggregation.** See D4.

### 1.5 Controller organisation

*Detail:* [03_controller_and_top.md](03_controller_and_top.md)

- **Job acceptance.** `(N, K, M, s)` is sampled on the edge with `start && ready`; `job_bias = s ? 2^(s−1) : 0` is computed once per job. In the Base design `ready = 1` only while idle.
- **Issue side `(br, bc)`.** A pass launches when all five conditions hold: (1) the required rows are loaded; (2) `inflight < 2`; (3) `image_reader.pipe_busy == 0` and `kernel_feeder.col0_busy == 0`; (4) output half `br % 2` is free; (5) `since_end ≥ GAP_END`.
- **Ring-buffer write grant (Base).** `img_allow` registers `ring_ok && !ir_rd_busy && !start_pass && !can_start`, with `ring_ok = (rows_written < 8·br + 32)`. Compute has priority; image reads start 2 cycles after `start_pass`, so a granted write completes strictly before any read uses Port 0.
- **Write side `(wbr, wbc, pv)`.** Writes 16 consecutive 4-pixel cycles from `output_stage` into `output_sram` with column-boundary byte enables, pushes each completed 8-row block to `output_streamer` (`blk_push`) and releases the half on `blk_done`.
- **Output stream.** [`output_streamer.v`](../rtl/output_streamer.v) repacks rows into continuous row-major words (unused bytes of the last word are 0), honours `out_ready` back-pressure and pulses `done` for exactly one cycle after the last word — see [02_output_path.md](02_output_path.md).

---

## 2. Memory: SRAM Macro Inventory

All bulk data (kernel, image, output) lives in PDK OpenRAM macros; **no flip-flop buffer holds bulk data**. Full wrapper description and testbenches: [memory_subsystem.md](memory_subsystem.md).

| Instance | PDK macro | Capacity | Organisation | Build | Role |
| :--- | :--- | :---: | :--- | :---: | :--- |
| `u_ksram.u_sram` | `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | 256 × 32 | Base + Ovl | Kernel weights (1 bank in Base; 2 banks of 64 words in Overlapped) |
| `u_isram.u_sram0` | `sky130_sram_2kbyte_1rw1r_32x512_8` | 2 KB | 512 × 32 | Base + Ovl | Base: 32-row image ring (`row % 32`) · Ovl: ping-pong unit 0 |
| `u_isram.u_sram1` | `sky130_sram_2kbyte_1rw1r_32x512_8` | 2 KB | 512 × 32 | Ovl only | Ping-pong unit 1 (preloads the next job) |
| `u_osram.u_sram` | `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | 256 × 32 | Base + Ovl | Output ping-pong buffer (2 halves × 8 rows × 16 words) |
| **Total** | | **Base 4 KB (3 macros) · Overlapped 6 KB (4 macros)** | | | **Limit: 8 KB** |

| | Base | Overlapped |
| :--- | ---: | ---: |
| Total SRAM capacity | **4 KB** | **6 KB** |
| Macro area (`design__instance__area__macros`) | **0.6660 mm²** | **0.9505 mm²** |
| Margin to the 8 KB limit | 4 KB | 2 KB |

Macros not used: `sky130_sram_1kbyte_1rw1r_8x1024_8` and `sram_1rw1r_32_256_8_sky130`.

---

## 3. Flip-Flop Inventory by Block

Counts are taken from the Yosys synthesis report of the submitted runs (`06-yosys-synthesis/reports/stat.rpt`, LibreLane 3.0.14) and agree exactly with `design__instance__count__class:sequential_cell` in [`final/metrics.json`](../final/metrics.json) (**5,458**) and [`final_overlapped/metrics.json`](../final_overlapped/metrics.json) (**5,544**).

| Block / module | FFs Base | FFs Ovl | What the block stores |
| :--- | ---: | ---: | :--- |
| `systolic_array` (64 × `pe`) | **3,776** | **3,776** | Per PE: 24 b `acc`, 24 b `bus_out`, 4 b `director`, 8 b `x_out` (60). Column-7 `x_out` is unused: 64 × 60 − 8 × 8 = 3,776 |
| `output_streamer` | **272** | **272** | 5 × 33 b output FIFO, 32 b `st2_data` SRAM capture register, 24 b repacking carry, row/word/stage 0–2 control, registered SRAM pins |
| `scaler` (× 4) | **262** | **262** | 32 b `prod_r` and 33 b `s1_scaled` per lane; valid-pipeline registers |
| `row_feeder` (8 lanes) | **256** | **256** | 8 × 32-bit pixel registers (one word per lane; no line buffering) |
| `kernel_feeder` | **223** | **225** | `kreg0`, `kbuf` (32 b each), column skew pipes (14 × 8 b + 14 b), latched K/gap/cols, word counters, registered SRAM read pins |
| `image_reader` | **153** | **156** | Lane-0 `(i, q)` counter, pass configuration, pipeline delay lines, registered SRAM/load outputs |
| `input_loader` | **146** | **151** | FSM, precomputed per-job row constants, 24 b row-aligner carry, registered SRAM write outputs |
| `kernel_gate` (× 8) | **128** | **128** | 16 b per column: element/gap/row counters, active flag, registered `req_q` |
| `output_stage` | **105** | **105** | 96 b drain-mux register `mux_q`, 8 b local `scale_q`, 1 b `scaler_en_q` |
| `controller` | **95** | **169** | Job configuration, bias, issue `(br, bc)` and write `(wbr, wbc, pv)` counters, `inflight`, `since_end`, `freed`, `img_allow`; Overlapped adds the `pend_*` slot and unit/bank state (+74) |
| `shifter` (× 4) | **32** | **32** | 8 b rounded/clamped output pixel per lane |
| `mux_director` | **5** | **5** | 5-bit drain-mux director counter |
| `conv_accel` (top) | **5** | **5** | 5-bit self-clearing `array_drain_cnt` driving `u_array.pipe_en` |
| `image_sram` / `output_sram` wrappers | **0** | **2** | Overlapped adds `rd0_unit_q`, `rd1_unit_q` |
| **Total** | **5,458** | **5,544** | Base: 4,770 `dfrtp_1` + 523 `dfstp_2` + 165 `dfxtp_1`, **101** ICGs · Overlapped: 4,854 + 525 + 165, **103** ICGs (+86 FFs). **Bulk data in FFs: none.** |

The array dominates (69 % of all flip-flops): they hold the working set only — operands, accumulators and pipeline registers — as required by the handout's memory rule.

---

## 4. Physical Implementation, `.lib` Fix and Signoff

### 4.1 SRAM `.lib` fix and its side effect

- **Problem.** The shipped `.lib` files declare `max_transition = 0.04 ns` on `addr0`, `addr1` and `wmask0`. No sky130 cell can drive that, so the flow stops with `RSZ-0090` (vendor issue [VLSIDA/sky130_sram_macros #4](https://github.com/VLSIDA/sky130_sram_macros/issues/4); fixed upstream in [OpenRAM PR #306](https://github.com/VLSIDA/OpenRAM/pull/306), not yet in the shipped files).
- **Fix applied.** Copies of both `.lib` files used (`sky130_sram_2kbyte_1rw1r_32x512_8`, `sky130_sram_1kbyte_1rw1r_32x256_8`) are kept in [`config/lib/`](../config/lib/) with those three limits set to `0.5 ns` (the library default). Both [`config.json`](../config/config.json) and [`config_overlapped.json`](../config/config_overlapped.json) point to the copies through relative `dir::lib/...` paths (macro declaration per [LibreLane *Using Macros*](https://github.com/librelane/librelane/blob/3.0.14/docs/source/usage/using_macros.md)).
- **Side effect (stated as required).** The vendor timing tables characterise input transitions only up to **0.04 ns**. Slower slews on macro pins are therefore **linearly extrapolated** by OpenSTA during timing and power analysis, so macro-pin timing is an extrapolation, not a characterised value. Macro timing and power are the vendor estimates and are identical for every team.

### 4.2 Flow checks and waivers

**No check was waived.** Every LibreLane 3.0.14 check ran to completion with 0 errors on both submitted designs, using LibreLane's **unmodified default SDC** (no custom SDC; no overridden IO-delay, uncertainty, transition, derating, load or driving-cell parameters):

| Build | `CLOCK_PERIOD` | Input / output delay | Clock uncertainty | Clock transition | SDC |
| :--- | ---: | ---: | ---: | ---: | :--- |
| Base | 9.50 ns | 1.90 ns (20 %) | 0.25 ns | 0.15 ns | [`final/sdc/conv_accel.sdc`](../final/sdc/conv_accel.sdc) |
| Overlapped | 11.00 ns | 2.20 ns (20 %) | 0.25 ns | 0.15 ns | [`final_overlapped/sdc/conv_accel.sdc`](../final_overlapped/sdc/conv_accel.sdc) |

| Signoff check (metric) | Base | Overlapped | Status |
| :--- | :--- | :--- | :---: |
| Detailed-route DRC (`route__drc_errors`) | 0 | 0 | PASS |
| Magic DRC (`magic__drc_error__count`) | 0 | 0 | PASS |
| KLayout DRC (`klayout__drc_error__count`) | 0 | 0 | PASS |
| Netgen LVS (`design__lvs_error__count`) | 0 | 0 | PASS |
| Antenna (nets / pins) | 0 / 0 | 0 / 0 | PASS |
| GDS XOR (`design__xor_difference__count`) | 0 | 0 | PASS |
| Setup at typical corner (`nom_tt`) | 0 violations, WS **+0.784 ns** | 0 violations, WS **+1.370 ns** | PASS |
| Hold, all 9 PVT corners | 0 violations, worst **+0.136 ns** (`max_ff`) | 0 violations, worst **+0.101 ns** (`nom_ff`) | PASS |

Sources: [`final/metrics.json`](../final/metrics.json), [`final_overlapped/metrics.json`](../final_overlapped/metrics.json), full tables in [metrics.md](metrics.md).

**Flow-configuration notes (disclosed for completeness; none is a waiver):**

1. **Magic DRC on SRAM macros.** Flattening the raw OpenRAM bit-cell layout in Magic yields ~16.4 M false foundry-SRAM-rule errors, and `MAGIC_DRC_USE_GDS: false` reports 1,318 false `nwell.4` errors on LEF abstracts. The configuration uses `MAGIC_DRC_USE_GDS: true` together with `MAGIC_DRC_MAGLEFS`, substituting the PDK's official Magic macro abstracts (`pdk_dir::libs.ref/sky130_sram_macros/maglef/*.mag`). Magic then checks all standard cells, macro pin connections and routing (**0 errors**), while **KLayout DRC independently checks the complete, un-abstracted GDS, macros included (0 errors)**. The check still runs and still passes.
2. **Timing corners.** As the handout specifies, timing is judged at the typical corner only (the SRAM macros ship typical-corner `.lib` files only). Setup is **not** met at the other corners (worst-corner setup slack −8.289 ns Base / −8.027 ns Overlapped, `8576` / `5191` violating paths), which is the expected consequence of timing the design against the typical corner; hold is nevertheless clean in all 9 corners.
3. **Non-blocking STA warnings.** Max-slew / max-capacitance / max-fanout warnings remain, mostly on long macro `din0` routes and `dont_touch` input-hold pins:

   | | Base (`nom_tt`) | Overlapped (`nom_tt`) |
   | :--- | :--- | :--- |
   | Max slew | 1,052 (worst 2.23 ns vs 0.75 ns limit, `u_osram.u_sram/din0[26]`) | 1,386 (worst 1.93 ns) |
   | Max capacitance | 85 (worst 0.302 pF vs 0.200 pF) | 112 (worst 0.362 pF) |
   | Max fanout | 133 (worst 16 vs 10) | 101 (worst 18 vs 10) |
   | Summed over 9 corners | 19,044 slew · 154 cap | 19,255 slew · 210 cap |

   *Mitigation:* weak `_1` synthesis drivers are excluded (`config/lib/no_synth_hd.cells`), giant delay buffers (`clkdlybuf4s*`, `dlymetal6s*`) are excluded, LibreLane's 20 % slew/cap resizer margins are kept, and utilisation is moderate (30.5 % / 36.9 %, `PL_TARGET_DENSITY_PCT = 55`).

---

## 5. PPA Results of the Submitted Run

All values come from [`final/metrics.json`](../final/metrics.json) (the run whose `final/` folder is submitted) at the typical corner `nom_tt_025C_1v80`, using the handout's formulas:

- **Effective clock period** $T_\text{eff} = \text{CLOCK\_PERIOD} - \text{timing\_\_setup\_\_ws\_\_corner:nom\_tt\_025C\_1v80}$
- **Area** = `design__instance__area__stdcell` + `design__instance__area__macros` (die area excluded)
- **Time** = cycles × $T_\text{eff}$ · **Energy** = `power__total` × Time
- **Reference workload `p6`**: two jobs, $N=64,K=3$ and $N=64,K=16$

### 5.1 Scorecard

| Metric | Initial baseline (25 ns, 4 macros) | **Submitted Base** (`final/`) | Change vs. baseline |
| :--- | ---: | ---: | ---: |
| `CLOCK_PERIOD` | 25.00 ns | **9.50 ns** | |
| Worst typical setup slack | | **+0.784 ns** | |
| **Effective clock $T_\text{eff}$** | 14.316 ns (69.9 MHz) | **8.716 ns (114.73 MHz)** | −39.1 % |
| **Area (stdcell + macros)** | 1.5705 mm² (0.6200 + 0.9505) | **1.1778 mm²** (0.5119 + 0.6660) | −25.0 % |
| **Total power** | 30.81 mW | **11.27 mW** (internal 6.24 · switching 4.99 · leakage 38.2 µW) | −63.4 % |
| **`p6` cycles** | 25,775 | **21,206** (3,757 + 17,449) | −17.7 % |
| **`p6` time** | 0.3690 ms | **0.1848 ms** | −49.9 % |
| **`p6` energy** | 11.367 µJ | **2.082 µJ** | −81.7 % |
| Die area / utilisation | 2.400 mm² / 44.4 % | 2.400 mm² / 30.5 % (83,001 cells) | |
| Total wirelength | | 1.575 m | |
| Signoff (DRC / LVS / antenna / XOR / hold) | | **all clean** | |

Public-test breakdown of the Base design (cycles, time, energy per job) is in [metrics.md §2.4](metrics.md); the tuning history (24 logged runs, 11 clean) is summarised in [metrics.md §5](metrics.md) and planned in [optimizations.md](optimizations.md).

### 5.2 How timing, area and power were closed

Sweeps from 25 ns → 15 ns → 11 ns → 9.5 ns and from a 4-macro to a 3-macro floorplan removed five structural bottlenecks:

1. **3-macro ring floorplan.** Removing `u_isram.u_sram1` and centring `u_isram.u_sram0` cut macro area by **0.2845 mm²** (0.9505 → 0.6660 mm²), and routed wirelength to 1.575 m: area −25.0 %.
2. **Half-cycle SRAM read.** OpenRAM launches `dout1` on the falling edge (slack $= P/2 - d_\text{comb}$). Capturing it directly into the clock-gated `st2_data` register removes every mux from that half-cycle path and enables a 9.5 ns clock.
3. **Full-cycle datapath.** Brent-Kung prefix adders, removal of operand-isolation AND trees, and registered `mux_q` / `scale_q` / `req_q` reduced the typical critical path from 13.6 ns to **8.716 ns**.
4. **Input hold and reset removal.** `u_hold_dly` (3 stages) and `u_rst_dly` (2 stages) + `u_rst_root` closed all 9-corner hold checks without excessive internal hold buffering.
5. **PnR and power closure.** `RSZ_CORNERS` limited to typical and fast corners (`*tt*`, `*ff*`), `RUN_POST_GRT_RESIZER_TIMING: true`, input port diodes (`DIODE_ON_PORTS: "in"`) with 5/8 antenna-repair iterations, and gating `u_array.pipe_en` through `array_drain_cnt` delivered clean signoff at **11.27 mW**.

---

## 6. Bonus: Overlapped Jobs Beside the Base Design

*Detail:* [06_bonus_overlapped_edits.md](06_bonus_overlapped_edits.md) · *Build:* `+define+OVERLAPPED` · *Run:* [`final_overlapped/`](../final_overlapped/)

### 6.1 Mechanism

The Overlapped build raises `ready` early, as soon as the input side can accept a new job, so job $k+1$ preloads while job $k$ computes and flushes. It adds:

- **Dual-bank `kernel_sram`** — job $k+1$'s kernel loads into the idle 64-word bank.
- **Dynamic ping-pong `image_sram`** — both 2 KB macros (units 0/1); the pending job preloads into the unit the running job has released.
- **1-deep pending-job slot** (`pend_*`) with a second set of configuration registers; on job $k$'s `done`, `promote_pend` copies it into the active registers and job $k+1$ can issue its first pass in the next cycle.
- **Hazard protection.** `allow_second_unit` back-pressure on `in_ready`; the protocol monitor asserts **0** simultaneous read/write conflicts on any SRAM unit or bank in every test.

Each job keeps its own configuration, outputs leave in job order and every job ends with its own one-cycle `done`. Overlap hides *loading*, not computation (limits in [06 §10](06_bonus_overlapped_edits.md)).

### 6.2 Area, power and clock, beside the Base design

| Metric | Base | Overlapped | Delta |
| :--- | ---: | ---: | ---: |
| SRAM macros / capacity | 3 / 4 KB | 4 / 6 KB | +1 macro, +2 KB |
| Macro area | 0.6660 mm² | 0.9505 mm² | +0.2845 mm² |
| Std-cell area | 0.5119 mm² | 0.5152 mm² | +0.0033 mm² |
| **Total area (PPA)** | **1.1778 mm²** | **1.4657 mm²** | **+24.4 %** |
| Flip-flops | 5,458 | 5,544 | +86 (+1.6 %) |
| `CLOCK_PERIOD` / $T_\text{eff}$ | 9.50 / 8.716 ns | 11.00 / 9.630 ns | +10.5 % |
| **Total power** | **11.27 mW** | **77.87 mW** | ×6.9 |
| Signoff | all clean | all clean | |

The Overlapped power figure is OpenSTA's vectorless activity estimate; it is dominated by the concurrently active preload and pending-job control paths, not by the +0.0033 mm² of added standard cells.

### 6.3 Batch total cycles (first `start && ready` to last `done`)

| Batch | Jobs | Base | Overlapped | Saved | Change |
| :--- | :--- | ---: | ---: | ---: | ---: |
| `p4` (public) | 3 (16/2, 40/7, 16/3) | 3,294 | **3,011** | 283 | −8.6 % |
| `p6` (public reference) | 2 (64/3, 64/16) | 21,207 | **19,674** | 1,533 | −7.2 % |
| `b01_big_small` | 5 mixed | 24,078 | **22,438** | 1,640 | −6.8 % |
| `e08_short_passes` | 8 small images | 2,950 | **2,216** | 734 | −24.9 % |
| `r02_all_shifts` | 11 ($s=0..31$) | 5,455 | **4,549** | 906 | −16.6 % |
| `r03_scales` | 6 ($M=1..255$) | 1,631 | **1,304** | 327 | −20.0 % |

On `p6` the second job's kernel and first 32 image rows are preloaded behind the first job's compute, saving **1,533 cycles (−7.2 %)**; batches of many small jobs, where load latency dominates, save **16.6–24.9 %**. Converted to the handout's time/energy convention for `p6` (batch cycles × $T_\text{eff}$): Overlapped **0.1895 ms** and **14.75 µJ** vs. Base **0.1848 ms** and **2.082 µJ**. The faster-clock, smaller, lower-power Base design is therefore the stronger PPA point and is the one graded for correctness and PPA; the overlapped design demonstrates the cycle benefit on multi-job batches.

> *Convention note:* [metrics.md](metrics.md) reports **per-job** cycle sums (each job from its acceptance to its `done`), e.g. 21,108 for Overlapped `p6`, which is not comparable with the batch totals above.

---


## 7. Team Contributions

*Full breakdown:* [contributions.md](contributions.md)

| Member | GitHub | Main responsibilities |
| :--- | :--- | :--- |
| **Habiba Mahmoud** | [@HabibaMahmoud2005](https://github.com/HabibaMahmoud2005) | Overall design · **output system** · optimization and tuning |
| **Ali Tharwat** | [@Ali-Tharwat8](https://github.com/Ali-Tharwat8) | Overall design · simulation · **input system** · tuning |
| **Mariam Ramadan** | [@mariamramadan0306](https://github.com/mariamramadan0306) | Overall design · **input system** · tuning |
| **Youssef Afify** | [@Youssef-Afify](https://github.com/Youssef-Afify) | Overall design · simulation · **output system** · tuning |

| Project area | Contributors | Scope (modules) |
| :--- | :--- | :--- |
| Architecture, RTL and testbenches | All members | System architecture, module design, integration, controller and top |
| Simulation environment | Ali, Youssef | Testbenches, regression suites, functional verification |
| Input system | Ali, Mariam | `input_loader`, `kernel_sram`, `image_sram`, `image_reader`, `row_feeder`, `kernel_feeder`, `kernel_gate` — [01](01_input_path.md), [04](04_feeding_computation.md) |
| Output system | Habiba, Youssef | `mux_director`, `scaler`, `shifter`, `output_stage`, `output_sram`, `output_streamer` — [02](02_output_path.md) |
| Optimization and PPA tuning | All members | Timing, area and power optimization, then physical-design tuning with LibreLane — [optimizations.md](optimizations.md) |

All members reviewed architectural decisions, debugged integration issues, ran full-design simulations and tracked optimization results.

---

## 8. Verification Summary

*Commands:* [commands.md](commands.md) · *Per-job results:* [`results/rtl_tests.md`](../results/rtl_tests.md), [`results/gls_tests.md`](../results/gls_tests.md), [`results/rtl_overlapped_tests.md`](../results/rtl_overlapped_tests.md), [`results/gls_overlapped_tests.md`](../results/gls_overlapped_tests.md)

Correctness is judged by gate-level simulation of the submitted netlist; both `final/` and `final_overlapped/` were simulated at gate level with the provided testbench and the PDK macro models.

| Suite | Base | Overlapped |
| :--- | :--- | :--- |
| Unit and subsystem testbenches (`tb/tb_*.v`, 11 benches) | **11 / 11 PASS** | **11 / 11 PASS** |
| RTL full-chip regression + protocol monitor (`tb_top_monitor`) | **147 / 147 PASS**, 550,592 cycles, 0 monitor errors | **147 / 147 PASS**, 614,458 cycles, 0 monitor errors |
| **Gate-level simulation** of the submitted netlist (`nl/conv_accel.nl.v`) | **147 / 147 PASS**, cycle-exact with RTL | **147 / 147 PASS**, cycle-exact with RTL |

- **Test set.** 25 suites: the 6 public tests ([`tests/public/`](../tests/public/)) and 19 own suites ([`tests/mine/`](../tests/mine/)), generated with the gold model [`model/gold.py`](../model/gold.py).
- **Unit benches.** `tb_pe`, `tb_systolic_array`, `tb_input_loader`, `tb_input_srams`, `tb_image_reader`, `tb_feeders`, `tb_input_to_array`, `tb_scaler`, `tb_output_stage`, `tb_output_sram`, `tb_output_streamer` (per-bench results: [metrics.md §4.2](metrics.md)).
- **Arithmetic.** `dadda_mac_8x8_24`, `dadda_mul_24x8`, `brent_kung_24` and `kogge_stone_32` match behavioural `*` / `+` for all 65,536 `(a, b)` pairs × 4 operand patterns (0 mismatches).
- **Stress coverage.** Edge sizes ($S=1$, $S=63$, $N \bmod 4 \ne 0$); **every** output size $S = 1..63$ (`b03_all_sizes`, covering every row-aggregation height 1–8); maximum accumulation `0xFE0100` with 33-bit scaler overflow at $s=31$; full sweeps of $s = 0..31$ and $M = 1..255$ (including exact-half rounding); heavy input and output stalls (`s01`–`s04`); ring-buffer wrap-around at $N=64$, $K=16$; back-to-back mixed-size jobs over stale SRAM contents.

---

## 9. Documentation Map and Reproduction

| Document | Content |
| :--- | :--- |
| [project.pdf](project.pdf) | Project handout (specification and rubric) |
| [01_input_path.md](01_input_path.md) | Input stream → SRAM: loader FSM, row re-alignment, write addressing |
| [02_output_path.md](02_output_path.md) | Drain mux, scaler (33-bit proof), output SRAM ping-pong, streamer |
| [03_controller_and_top.md](03_controller_and_top.md) | Top-level contract, hold delays, controller, pass overlap, ready/done |
| [04_feeding_computation.md](04_feeding_computation.md) | Pass geometry, `image_reader`, `row_feeder`, kernel packets, alignment proof |
| [05_compute_core.md](05_compute_core.md) | PE, self-timed drain, Dadda MAC, prefix adders, clock gating |
| [06_bonus_overlapped_edits.md](06_bonus_overlapped_edits.md) | Overlapped-jobs design |
| [memory_subsystem.md](memory_subsystem.md) | SRAM wrappers, timing contract, `.lib` fix, tests |
| [metrics.md](metrics.md) | Final PPA, verification and tuning report |
| [optimizations.md](optimizations.md) | Optimization plan and success criteria |
| [commands.md](commands.md) | Every command: simulation, flow, packaging, audit |
| [contributions.md](contributions.md) | Team responsibilities |

**Reproduce the results** (details in [commands.md](commands.md)):

```bash
make unit            # 11 unit and subsystem testbenches
make metrics         # PPA of the Base run      (make metrics-ovl for Overlapped)
```

Flow configurations: [`config/config.json`](../config/config.json) (Base) and [`config/config_overlapped.json`](../config/config_overlapped.json) (Overlapped); every path is relative (`dir::` / `pdk_dir::`).

**External references:** [Project handout](project.pdf) · [LibreLane 3.0.14 — Using Macros](https://github.com/librelane/librelane/blob/3.0.14/docs/source/usage/using_macros.md) · [sky130_sram_macros issue #4](https://github.com/VLSIDA/sky130_sram_macros/issues/4) · [OpenRAM PR #306](https://github.com/VLSIDA/OpenRAM/pull/306)
---
