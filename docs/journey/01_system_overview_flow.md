# Stage 01 — System Overview (Flow & Architecture)

## 1. What `conv_accel` Computes

`conv_accel` is a streaming 2D convolution accelerator operating on unsigned 8-bit images ($N \times N$, $N \in [16, 64]$) and unflipped unsigned 8-bit kernels ($K \times K$, $K \in [2, 16]$), with stride 1 and no padding. It produces $S \times S$ 8-bit output pixels ($S = N - K + 1 \in [1, 63]$):

$$y[r][c] = \min\!\left(\left\lfloor \frac{\text{acc}[r][c] \cdot M + 2^{s-1}}{2^s} \right\rfloor,\ 255\right), \quad \text{acc}[r][c] = \sum_{i=0}^{K-1}\sum_{j=0}^{K-1} I[r+i][c+j] \cdot W[i][j]$$

- **Scale & Shift**: $M \in [1, 255]$, $s \in [0, 31]$. Exact halves (`x.5`) round up; when $s = 0$, the rounding bias is `0`.
- **Throughput Goal**: Minimize $\text{Time} = \text{Cycles} \times T_{\text{eff}}$, $\text{Area} = \text{Stdcell} + \text{Macros}$, and $\text{Energy} = \text{Power} \times \text{Time}$ on the reference workload (`p6`: $N=64, K=3$ followed by $N=64, K=16$).

---

## 2. End-to-End Chip Dataflow

```
                  ┌──────────────────────────────────────────────────────────────────┐
                  │                         controller.v                             │
                  │  (Job FSM, Tile Scheduler, Pass Overlap, Early Ph3, Row Agg)     │
                  └────────┬───────────────┬──────────────────────┬──────────────────┘
                           │               │                      │
  in_data[31:0] ──▶ input_loader ──┬──▶ kernel_sram (1 KB) ──▶ kernel_feeder (8× gate) ─┐
  in_valid / ready                 │                                                    ▼
                                   └──▶ image_sram (4 KB) ──▶ image_reader + row_feeder ─▶ systolic_array (8×8 OS)
                                                                                              │ bus_out[191:0]
  out_data[31:0] ◀─ output_streamer ◀─ output_sram (1 KB) ◀─ output_stage (mux + 4× scaler + 4× shifter)
  out_valid / ready
```

### The Five Hardware Stages (and Why Each Exists)
1. **Input Loader & SRAMs (`input_loader`, `kernel_sram`, `image_sram`)**: Unpacks the dense 32-bit input stream (kernel words first, then image words) into row-aligned 4 KB image SRAM and 1 KB kernel SRAM so every pixel is fetched once from off-chip and reused up to $K^2$ times on-chip.
2. **Feeders (`image_reader`, `row_feeder`, `kernel_feeder`, `kernel_gate`)**: Reads up to 2 image words/cycle (zero port conflicts) and 1 kernel word/4 cycles, skewing pixels horizontally (1 cycle/row) and weights vertically (2 cycles/column) so pixel and weight meet at the exact cycle in every PE.
3. **8×8 Output-Stationary Systolic Core (`systolic_array`, `pe`, `fast_arith`, `clk_gate`)**: Performs all 64 MACs/cycle in parallel using fused Dadda Carry-Save trees + Brent-Kung prefix adders, keeping 24-bit partial sums stationary inside each PE and draining them autonomously via 4-bit Directors.
4. **Output Pipeline (`output_stage`, `output_sram`, `output_streamer`)**: Demultiplexes 8 drained columns into 4 parallel 2-stage scalers + shifters, buffers completed 8-row blocks in a 1 KB ping-pong SRAM, and repacks rows into dense 32-bit output words with arbitrary `out_ready` backpressure.
5. **Controller (`controller`)**: Orchestrates job acceptance (`ready`/`start`/`done`), Early Phase 3 ($N > 32$), 2-pass overlap (`GAP_END = 10`), bottom-row tile aggregation (`pass_agg_h`), and (under `+define+OVERLAPPED`) multi-job preloading.

---

## 3. Lifecycle of One Job

1. **Reset (`rst_n = 0`)**: `ready`, `done`, `in_ready`, and `out_valid` are all held at `0`.
2. **Accept (`start && ready`)**: Configuration (`N, K, M, s`) is latched on the rising edge and may immediately change afterward. `controller` precomputes `S`, `nb_m1`, `last_sz`, and the 31-bit rounding bias `job_bias`.
3. **Load**: `input_loader` accepts $\lceil K^2/4 \rceil$ kernel words into `kernel_sram`, then $\lceil N^2/4 \rceil$ image words row-aligned into `image_sram`.
4. **Compute & Overlap**: As soon as rows `0..31` (or all rows if $N \le 32$) are written (`first_unit_done`), `controller` issues tile passes `(br, bc)` with up to 2 passes in flight simultaneously.
5. **Stream Out & Done**: Whenever a full tile row `br` finishes writing to `output_sram` half `br[0]`, `blk_push` hands that half to `output_streamer`. After the final output word transfers (`out_valid && out_ready`), `last_sent` pulses and `done` pulses for **exactly 1 cycle**.
6. **Next Job**: Jobs run back-to-back without reset. In **Base** mode, `ready` rises the cycle after `done`; in **Overlapped** mode (`+define+OVERLAPPED`), `ready` rises early to preload the next job into freed SRAM space.

---

## 4. Key Oral-Defense Takeaways
- **Why 6 KB SRAM instead of 8 KB?** 1 KB kernel + 4 KB image (two 2 KB macros, 32 rows × 16 words each) + 1 KB ping-pong output = 6 KB, leaving 2 KB margin under the 8 KB cap while supporting full $64 \times 64$ images and double-buffered outputs.
- **Why Output-Stationary?** At $K = 16$, each output takes 256 MACs; keeping sums inside 64 PEs avoids writing/reading 24-bit partial sums to SRAM across passes.
- **Why `24-bit` bus?** Max sum is $16^2 \times 255^2 = \text{0xFE0100}$, so top byte `8'hFF` never collides with a valid sum and cleanly multiplexes kernel packets and drained sums on one bus.
