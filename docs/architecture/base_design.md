# Base Architecture Specification — `conv_accel`

**Build target**: Default (`rtl/files.f`, `config/config.json`, `final/`) — `OVERLAPPED` **not** defined.  
**Compliance**: Graded for Correctness (10 pts) and PPA (4 pts) under CMPG307 rules (`docs/project.pdf`).

---

## 1. Functional Contract & Top-Level Interface

`conv_accel` computes 2D unsigned 8-bit unflipped convolution (stride 1, no padding) for image size $N \in [16, 64]$ and kernel size $K \in [2, 16]$, producing $S \times S$ outputs where $S = N - K + 1 \in [1, 63]$:

$$y[r][c] = \min\!\left(\left\lfloor \frac{\text{acc}[r][c] \cdot M + 2^{s-1}}{2^s} \right\rfloor,\ 255\right), \quad \text{acc}[r][c] = \sum_{i=0}^{K-1}\sum_{j=0}^{K-1} I[r+i][c+j] \cdot W[i][j]$$

with $M \in [1, 255]$ (`cfg_scale`), $s \in [0, 31]$ (`cfg_shift`), exact halves (`x.5`) rounded up, and for $s = 0$ no rounding bias ($2^{s-1} \to 0$).

### External Ports (`rtl/conv_accel.v`)

| Group | Port | Dir | Width | Behaviour |
| :--- | :--- | :---: | :---: | :--- |
| Clock/Reset | `clk`, `rst_n` | in | 1 | Rising-edge clock; async active-low reset (outputs `ready`, `done`, `in_ready`, `out_valid` = `0` in reset) |
| Config | `cfg_image_size`, `cfg_kernel_size`, `cfg_scale`, `cfg_shift` | in | 7, 5, 8, 5 | Sampled on job accept edge (`start && ready`) |
| Job Control | `start`, `ready`, `done` | in, out, out | 1 | **Base rule**: `ready = 1` **only while idle** (after reset and after `done`); `done` pulses 1 cycle after last output word transfer |
| Input Stream | `in_data`, `in_valid`, `in_ready` | in, in, out | 32, 1, 1 | 4 pixels/word (LSB first), kernel ($\lceil K^2/4 \rceil$ words) then image ($\lceil N^2/4 \rceil$ words on new word) |
| Output Stream | `out_data`, `out_valid`, `out_ready` | out, out, in | 32, 1, 1 | 4 pixels/word (LSB first), continuous row-major ($\lceil S^2/4 \rceil$ words), supports arbitrary `out_ready` stalls |

---

## 2. System Dataflow & Pipeline Structure

```
in_data[31:0] ─▶ input_loader ─┬─▶ kernel_sram (1 KB) ─▶ kernel_feeder (8× kernel_gate) ─┐
                               │                                                         ▼
                               └─▶ image_sram (4 KB)  ─▶ image_reader + row_feeder ─▶ systolic_array (8×8 OS PEs)
                                                                                         │ bus_out[191:0]
out_data[31:0] ◀─ output_streamer ◀─ output_sram (1 KB) ◀─ output_stage (mux_director + 4× scaler + 4× shifter)
```

### Design Philosophy
1. **Output-Stationary 8×8 Systolic Array**: Each of the 64 identical PEs (`pe.v`) holds one 24-bit partial sum (`acc`) across the entire $K \times K$ window, eliminating partial-sum SRAM traffic even for the largest kernel ($K = 16$, 256 MACs/output). Maximum possible sum is $16^2 \times 255^2 = 16{,}646{,}400 = \text{0xFE0100} < 2^{24}$.
2. **In-Band Tagging & Self-Timed Drain**: Because `acc[23:16]` can never equal `8'hFF` (max `8'hFE`), `8'hFF` unambiguously marks a kernel packet (`{8'hFF, valid, end, dir_init[3:0], 2'b00, weight[7:0]}`) on the shared 24-bit vertical bus. Every PE embeds a 4-bit **Director** counter seeded by the end packet so sums drain cleanly downward without any global drain control fanout.
3. **Stall-Free Compute Passes (Option B)**: Before issuing any pass of output block row `br`, `controller.v` verifies that ping-pong output SRAM half `br % 2` has been released by `output_streamer` (`br < freed + 2`). Once started, a pass never stalls mid-flight, keeping array control minimal and deterministic.
4. **Zero-Arbiter Dual-Port Image Schedule**: Storing every image row word-aligned (16 words/row stride) with tile column origin $C_0$ a multiple of 8 and padded row stream length $L = \lceil (\text{sc} + K - 1) / 4 \rceil \cdot 4$ guarantees that **Port A (`rd0`) always serves PE rows `0..3`** and **Port B (`rd1`) always serves PE rows `4..7`** with zero port conflicts.

---

## 3. Tiling, Large Kernels & Exact Cycle Alignment

### 3.1 Tile Decomposition
- Output $S \times S$ grid is partitioned into $\text{nb} \times \text{nb}$ tiles where $\text{nb} = \lceil S / 8 \rceil \in [1, 8]$.
- Normal tile `(br, bc)` has origin $R_0 = 8 \cdot \text{br}$, $C_0 = 8 \cdot \text{bc}$, height $\text{sr} = \min(8, S - R_0)$, width $\text{sc} = \min(8, S - C_0)$.
- **Large kernels ($K$ up to 16)** require no special multi-pass partial-sum storage: each PE simply accumulates all $K^2$ terms in one pass while `image_reader` streams $K$ consecutive input rows of length $L$ pixels ($K \cdot L$ cycles) and `kernel_feeder` streams $K$ kernel rows separated by $\text{gap} = L - K$ idle cycles (`24'hFF0000`).
- **Bottom-row aggregation**: When the last block row has height `last_sz <= 4`, full-width tiles (`bc < nb - 1`) are packed horizontally across the 8 PE rows within one pass (`pass_agg_h = last_sz`), cutting wasted vertical lanes by up to $8\times$.

### 3.2 Exact Timing Contract (Cycle $s$ = `start_pass`)
For pixel index $n = i \cdot L + q$ ($0 \le i < K$, $0 \le q < L$):
- **Image side (`image_reader` + `row_feeder`)**:
  - SRAM read for lane $r$: cycle $s + 2 + n + r$
  - `row_feeder` load (`ld_en`): cycle $s + 3 + n + r$
  - Pixel $n$ on `x_in[r]` (entering `PE(r, 0)`): cycle $s + 4 + n + r$
  - Reaches `PE(r, c)` after $c$ horizontal hops: cycle $s + 4 + n + r + c$
- **Kernel side (`kernel_feeder` + `kernel_gate`)**:
  - Registered read of word 0: cycle $s + 1$; arrives into `kreg0` at $s + 2$; `start_col0_reg` at $s + 3$; weight 0 exits col-0 gate at $s + 4$.
  - Column $c$ is skewed by $2c$ cycles (`st_pipe0/1`, `w_pipe0/1`), so weight $n$ enters `PE(0, c)` at $s + 4 + n + 2c$ and reaches `PE(r, c)` at $s + 4 + n + r + 2c$.
  - Because `PE(r, c)` computes `out[R0+r][C0+c]`, it needs pixel $n + c$ (offset $c$ columns to the right in the same input row) when weight $n$ arrives. Pixel $n + c$ reaches `PE(r, c)` at $s + 4 + (n + c) + r + c = s + 4 + n + r + 2c$ — **exact cycle match for every $(r, c, n)$!**

### 3.3 Self-Timed Drain Schedule
- `kernel_gate` seeds column $c$ with `GATE_SEED = {1, 3, 5, 7, 1, 3, 5, 7}` for $c = 0..7$.
- Every downward hop increments `k_dir_init` by `+1`, so `PE(r, c)` loads `seed(c) + r` when its end packet arrives and drains when its 4-bit counter hits `15` (`4'b1111`), after `15 - (seed(c) + r)` wait cycles.
- Total arrival time of `PE(r, c)`'s sum at the bottom edge of the array (`bus_out`, row 7):
  - For columns `0..3` (`seed = 1, 3, 5, 7`, skew `2c`): all 4 columns of row $r$ arrive **simultaneously** on the same cycle, in order `r = 7, 6, 5, 4, 3, 2, 1, 0` (8 consecutive cycles).
  - For columns `4..7` (`seed = 1, 3, 5, 7`, skew `2c = 8 + 2(c-4)`): all 4 columns of row $r$ arrive **simultaneously** exactly **8 cycles later**, again `r = 7..0`.
- `mux_director` detects column 0's end packet on `down_pass[191:168]`, loads its 5-bit `director_reg` with `{1'b0, k_dir_init}`, counts to `10000..10111` (selects cols `0..3`) then `11000..11111` (selects cols `4..7`), feeding 16 back-to-back 4-pixel cycles into the 4 parallel `scaler` + `shifter` lanes.

---

## 4. On-Chip Memory Hierarchy (6 KB SRAM ≤ 8 KB Limit)

All bulk storage resides strictly in 4 Sky130 OpenRAM macros (no flip-flop bulk buffers):

| Instance | Macro | Size | Organization | Port 0 (RW) | Port 1 (R) |
| :--- | :--- | :---: | :---: | :--- | :--- |
| `u_ksram.u_sram` | `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | `256 × 32` | `input_loader` write | `kernel_feeder` read |
| `u_isram.u_sram0` | `sky130_sram_2kbyte_1rw1r_32x512_8` | 2 KB | `512 × 32` | Loader write / Port A read (`rows 0..31`) | Port B read (`rows 0..31`) |
| `u_isram.u_sram1` | `sky130_sram_2kbyte_1rw1r_32x512_8` | 2 KB | `512 × 32` | Loader write / Port A read (`rows 32..63`) | Port B read (`rows 32..63`) |
| `u_osram.u_sram` | `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | `256 × 32` | `output_stage` write (ping-pong halves) | `output_streamer` read |
| **Total** | **4 PDK OpenRAM Macros** | **6 KB** | — | **25% headroom under 8 KB budget** | — |

- **Base-Mode Constant Folding**: Because `OVERLAPPED` is undefined in Base mode, `load_base_unit = 0`, `load_k_bank = 0`, `allow_second_unit = 1`, and the `pend_*` registers are omitted by `` `ifdef OVERLAPPED ``, trimming ~70 FFs and mux logic from `controller`, `input_loader`, `image_reader`, and `kernel_feeder`.
- **Early Phase 3 ($N > 32$)**: Even in Base mode (single job at a time), `image_sram` permits concurrent Port 0 writes to Unit 1 while Port A/B read Unit 0, allowing `controller` to begin computing tiles whose `tile_max_row < 32` as soon as `first_unit_done` pulses.

---

## 5. Module Inventory (20 RTL Files, Verilog-2005)

| Layer | Modules (`rtl/files.f` compile order) |
| :--- | :--- |
| Primitives | `clk_gate.v` (ICG wrapper → `sky130_fd_sc_hd__dlclkp_4`), `fast_arith.v` (`csa`, `brent_kung_24`, `kogge_stone_32`, `dadda_mac_8x8_24`, `dadda_mul_24x8`), `hold_delay.v` (`u_hold_dly`, `u_rst_dly`) |
| Input Subsystem | `input_loader.v`, `kernel_sram.v`, `image_sram.v`, `image_reader.v`, `row_feeder.v`, `kernel_gate.v`, `kernel_feeder.v` |
| Compute Core | `pe.v`, `systolic_array.v` |
| Output Pipeline | `scaler.v`, `shifter.v`, `mux_director.v`, `output_stage.v`, `output_sram.v`, `output_streamer.v` |
| Control & Top | `controller.v`, `conv_accel.v` |
