# Design Document: Convolution Accelerator (`conv_accel`)

CMPG307 VLSI, Fall 2026. sky130A, LibreLane 3.0.14, Verilog-2005.

> **Draft.** Values marked **TBD (opt1)** come from the LibreLane run of the submitted RTL (`final/metrics.json`) and must be filled in after that run. All cycle counts are measured in RTL simulation with `tb/tb_conv_accel.v`.

---

## 1. Summary

| Item | Value |
|---|---|
| Compute core | 8×8 output-stationary systolic array, 8-bit × 8-bit MAC, 24-bit accumulator per PE |
| Supported jobs | N = 16..64, K = 2..16 (any K in one pass), M = 1..255, s = 0..31 |
| SRAM | 4 PDK macros, **6 KB** (limit 8 KB): image 4 KB, kernel 1 KB, output 1 KB |
| Flip-flops | 5,086 (yosys, see section 6); 3,840 of them are in the 64 PEs |
| Clock | `CLOCK_PERIOD` = 24 ns |
| Reference workload (N=64 K=3 + N=64 K=16) | **23,628 cycles** (base controller: 25,775) |
| Verification | 6 public + 18 team tests (84 jobs) pass in RTL with 0 protocol-monitor errors; 10 unit testbenches pass; gate-level: **TBD (opt1)** |
| Overlapped jobs (bonus) | Not implemented: `ready` is 1 only while idle (base design) |

---

## 2. Architecture

```
in_data ─► input_loader ─┬─► kernel_sram (1 KB) ─► kernel_feeder (8 kernel_gate) ─► w_in[191:0] (top edge)
                         └─► image_sram (2×2 KB) ─► image_reader + row_feeder ──────► x_in[63:0]  (left edge)
                                                                    systolic_array 8×8
                                                                           │ bus_out (bottom edge)
                    out_data ◄─ output_streamer ◄─ output_sram (1 KB) ◄─ output_stage (×M, round, >>s, clamp)
                                                  controller: job FSM, tile sequencing, output writes, done
```

One job runs in this order: accept → load (kernel, then image) → one pass per 8×8 output tile → stream out → `done`. Output streaming overlaps the passes (output ping-pong, section 2.5).

### 2.1 Dataflow and mapping (output-stationary)

- **Mapping:**
  - Each pass computes an output tile of `sr × sc ≤ 8 × 8` pixels.
  - PE(r,c) accumulates the full K×K sum of `out[R0+r][C0+c]`.
  - The sum leaves the PE only once, when it is complete. This is why no partial sums are ever stored in SRAM.
- **Pixels:** lane `r` of the left edge streams input rows `R0+r+i` (i = 0..K−1). From each row it sends `L` pixels, starting at column `C0`.
  - `Lr = sc + K − 1` pixels are needed.
  - **`L = ceil(Lr/4)·4`** are sent, so every kernel row starts on an SRAM word boundary.
  - Pixels move one PE to the right per cycle, and lane `r` starts `r` cycles late.
- **Weights:** column `c` receives the same weight stream `2c` cycles late.
  - The stream is K weights, then `L − K` idle cycles, repeated K times.
  - Weights move one PE down per cycle.
  - With these skews, weight `m = i·L + j` meets pixel `X[R0+r+i][C0+c+j]` in PE(r,c), which is exactly the convolution term (the kernel is not flipped, as in `model/gold.py`).
- **Cost of a pass:** `K·L` cycles of weights.
  - The padding to a multiple of 4 wastes at most 3 cycles per kernel row.
  - In exchange, the image read schedule is fixed and conflict-free (section 2.3).

### 2.2 Large kernels

- **K = 16 runs in a single pass, like every other K.** No kernel splitting, no partial sums, no extra storage.
- **Accumulator width:** the largest sum is `256 · 255 · 255 = 16,646,400 = 0xFE0100`, which fits the 24-bit accumulator. The top byte is at most `0xFE`, so a sum is never mistaken for a kernel packet (tag `0xFF`).
- **Kernel storage:** the 1 KB kernel SRAM holds the dense K² bytes (at most 256).
- **Cost:** a K=16 pass is long (395 cycles for a full tile), but its 64 PEs are busy most of that time:

| Full 8×8 tile | Cycles between passes | Useful MACs | MACs / cycle | Array use |
|---|---:|---:|---:|---:|
| K = 3 | 46 | 576 | 12.5 | 20% |
| K = 16 | 395 | 16,384 | 41.5 | 65% |

### 2.3 Memory

| Buffer | Macro | Capacity | Layout | Why this size |
|---|---|---:|---|---|
| Image | 2 × `sky130_sram_2kbyte_1rw1r_32x512_8` | 4 KB | Unit = `row[5]`; `addr = {row[4:0], word[3:0]}`, a fixed 16-word slot per row | A 64×64 image is 4,096 B. A fixed 16-word row slot keeps the address a bit concatenation, with no multiplier |
| Kernel | 1 × `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | Dense: words 0..ceil(K²/4)−1 | 256 B are needed. The 1 KB macro is the smallest one in the PDK |
| Output | 1 × `sky130_sram_1kbyte_1rw1r_32x256_8` | 1 KB | `addr = {row % 16, word}`: 16 rows × 16 words, two halves of 8 rows | One output block (8 rows × at most 63 pixels) per half: ping-pong between compute and streaming |
| **Total** | 4 macros | **6 KB ≤ 8 KB** | | |

- **Image read bandwidth:**
  - The 8 lanes need 8 words every 4 cycles, which is 2 reads per cycle.
  - Because `L` is a multiple of 4 and `C0` a multiple of 8, lane `r` needs a word exactly when `(t + 3 − r) mod 4 = 0`. So in every cycle exactly one lane of rows 0–3 and one lane of rows 4–7 need a word.
  - **Port A** (port 0 of the addressed unit) always serves rows 0–3, and **port B** (port 1) rows 4–7. No arbiter is needed, and the 2-reads-per-cycle limit holds by construction.
- **Read timing:** the PDK model drives `dout` to X 1 ns after every clock edge, so read data is valid in the cycle after the request only. Every consumer captures it on that edge. For this reason nothing may stall the feeders or the array once a pass has started (**"Option B"**, section 2.6).
- **No flip-flop buffers for bulk data:**
  - `row_feeder` holds one 4-byte word per lane (256 flip-flops).
  - `kernel_feeder` holds one 4-byte word plus the 2-cycle column skew.
  - The output streamer FIFO holds 3 words.

### 2.4 Input side

- **`input_loader`:** takes `ceil(K²/4)` kernel words, then `ceil(N²/4)` image words, at 1 word per cycle.
  - The image stream packs rows back to back.
  - A 0–3 byte carry register re-aligns them into the 16-word row slots. Bytes after column N−1 are written as 0.
  - When the carry alone completes a row end, one **flush cycle** (`in_ready = 0`) writes it.
  - Load time = words + flush cycles: 1,028 cycles for N=64 K=3, and 1,089 for K=16.
- **`image_reader`:** generates the whole image read schedule of a pass, meaning the SRAM addresses and the row-feeder load and shift strobes.
  - It uses one `(kernel row, column)` counter for lane 0, plus a delay line for lanes 1–7. Lane `r` is lane 0 delayed by `r` cycles, so no divide by `L` is needed.
  - It reads only words with `q < Lr`, so a word that was never written is never read. In gate-level simulation an X from an unwritten word would otherwise poison the PE director.
  - 142 flip-flops.
- **`kernel_feeder`:**
  - Column 0 has a 4-byte register.
  - Columns 1–7 get the column-0 stream through 2-cycle skew registers.
  - Each column has its own `kernel_gate`: element, gap and row counters, plus the packetizer.
  - It reads exactly `ceil(K²/4)` kernel words per pass, each 1 cycle before its last byte is used.

### 2.5 Array drain and output side

- **Self-timed drain:**
  - The last weight of a pass carries `end = 1` and a 4-bit counter seed.
  - Each PE loads `seed + r` into its director and counts up to 15, then drives its sum onto the vertical bus.
  - With seeds 1, 3, 5, 7 (`= 2c + 1`), the 32 PEs of columns 0–3 drain in the same cycle, and columns 4–7 drain 8 cycles later.
  - Each column then shifts its 8 sums out at the bottom, row 7 first. No extra wiring or output registers are needed.
- **`output_stage`:**
  - A 5-bit director selects columns 0–3, then 4–7 (8 cycles each), so only **4 scalers instead of 8** are needed.
  - Each lane computes `(acc·M + 2^(s−1)) >> s`, then saturates to 255.
  - Adding `2^(s−1)` before the shift implements "exact halves round up" with no divider. The intermediate value has 33 bits.
  - 2 pipeline stages; 16 pixel cycles per pass.
- **Output writes (controller):**
  - Each pixel cycle is written to `output_sram` at `{row % 16, word}`.
  - Byte enables zero the bytes past column S−1.
  - `blk_push` hands a finished 8-row block to the streamer.
- **`output_streamer`:**
  - Reads the finished blocks in raster order.
  - Drops each row's padding bytes and repacks the pixels into dense words, with a 0–3 byte carry across row ends.
  - Sends them through a 3-entry FIFO with a credit rule, so `out_ready = 0` never loses a word.
  - A half is released (`blk_done`) as soon as its last word has been read.

### 2.6 Controller

| State | Action |
|---|---|
| `IDLE` | `ready = 1`. On `start && ready`: latch K, M, s and S = N−K+1. `start_load` is given on the accept edge itself, because the loader samples `cfg_*` there and the testbench changes `cfg_*` right after the accept |
| `LOAD` | Wait for `load_done` |
| `RUN` | **Issue side:** start the next tile pass (row-major tile order). **Write side:** turn the 16 pixel cycles of each pass into `output_sram` writes |
| `FLUSH` | Wait for `last_sent`, then `done` for 1 cycle |

A pass starts when all of these hold:
1. **Both feeders are idle.** `start_pass` restarts their pipelines.
2. **The output half of its block is free:** block `br` waits for `blk_done` of block `br − 2`. This is the **only** point where `out_ready` back-pressure stops compute, and it acts before a pass starts, never during one (Option B).
3. **At most 2 passes are in flight.**
4. **The pass spacing rule holds:** at least 12 cycles have passed since the previous pass's last weight left the feeder (section 3).

`ready` is a flop that resets to 0, so `ready`, `done`, `in_ready` and `out_valid` are all 0 during reset.

---

## 3. Optimization: Pass Overlap

- **Base controller:** the next pass started only after the previous pass had written all 16 of its pixel cycles, about `ml + 39` cycles after its own start.
- **Now:** the next pass starts while the previous one drains.
- **Spacing rule:** with `E` = the cycle the previous pass's end packet leaves `kernel_feeder`:
  - PE(0,0) drains at `E + 15`, and columns 4–7 at `E + 23`.
  - The next pass starts at `start' ≥ E + 12`, so its first weight reaches PE(r,c) at `start' + 4 + r + 2c`, after every PE's drain.
  - This bound is exact: the protocol monitor finds lost or mixed weights with 1 cycle less (`GAP_END = 9`) and none at 12 (`GAP_END = 10`).

| Job | Base cycles | Pass overlap | Change |
|---|---:|---:|---:|
| N=64, K=3 | 5,223 | 4,012 | −23.2% |
| N=64, K=16 | 20,552 | 19,616 | −4.6% |
| **Reference workload** | **25,775** | **23,628** | **−8.3%** |
| All 84 test jobs | 464,465 | 438,354 | −5.6% |

- **Cost:** +14 flip-flops and +97 generic cells (+0.2%), in the controller only.
- Details: [`optimizations.md`](../optimizations.md) and [`metrics_option1.md`](../metrics_option1.md).

### Where the remaining cycles go (reference workload, pass overlap)

| Job | Load | Passes | Final flush | Note |
|---|---:|---:|---:|---|
| N=64, K=3 | 1,028 | ≈ 2,900 | 99 | 64 passes of ≈ 46 cycles |
| N=64, K=16 | 1,089 | ≈ 18,500 | 17 | 49 passes; the 13 partial tiles (1 row or 1 column wide) take about 22% of the job for 97 of its 2,401 outputs |

- **Compute bound:** the workload has 649,252 MACs, so 64 PEs need at least 10,145 cycles. The design takes 23,628 cycles, an average of 27.5 MACs per cycle (43% of peak).
- **Not implemented:**
  - **Merging the leftover output rows into one pass** (≈ −8%). Each PE row would need its own column offset.
  - **Starting compute before the whole image is loaded** (≈ −4%). This needs the image SRAM units' write and read ports to be used separately.

---

## 4. Physical Design

| Setting (`config/config.json`) | Value | Reason |
|---|---|---|
| `CLOCK_PERIOD` | 24 ns | The base run closes setup and hold at all 9 corners (worst setup slack +0.877 ns at `max_ss_100C_1v60`). Timing is judged at the typical corner, where the base run's slack is +9.684 ns (T_min = 14.32 ns) |
| `DIE_AREA` | 1600 × 1500 µm (absolute) | Room for the 4 macros (0.95 mm²) with 25 µm halos. Die area is not part of the area score |
| Macro placement | Image units at the bottom (x = 50 and 860); kernel and output macros at the top (x = 50 and 1070) | Macros along the bottom and top edges, leaving the middle of the die for the standard cells (64 PEs) *(team: confirm or give the reason)* |
| `FP_PDN_MULTILAYER`, `PDN_MACRO_CONNECTIONS` | All 4 macros on `vccd1`/`vssd1` | Required for the macro power pins |
| Macro `.lib` | `config/lib/*_TT_1p8V_25C.lib` (fixed copies) | See section 5 |

---

## 5. SRAM `.lib` Fix and Its Side Effect

- **Problem:** in the shipped `.lib` files, the input pins `addr0`, `addr1` and `wmask0` carry `max_transition = 0.04 ns`. No sky130 cell can drive an edge that fast, so the flow stops with RSZ-0090 (vendor issue VLSIDA/sky130_sram_macros #4).
- **Fix:** we keep copies in `config/lib/` with those three values set to **0.5 ns**, the library default and the value of the vendor's generator fix (OpenRAM PR #306). Exactly 3 lines differ from the PDK file in each copy.
- **Side effect:** the macro timing tables stop at an input slew of 0.04 ns. STA therefore **extrapolates** the macro setup and hold times and the clock-to-q for slower input edges (up to 0.5 ns), so the macro timing at those pins is an estimate.

---

## 6. Flip-Flops per Block

Generic yosys synthesis (`synth -top conv_accel`) of the submitted RTL. Instances are counted.

| Block | Instances | Flip-flops | What they store |
|---|---:|---:|---|
| `pe` (in `systolic_array`) | 64 × 60 | **3,840** | `x_out` 8, `bus_out` 24, `acc` 24, `director` 4 |
| `row_feeder` | 1 | 256 | 8 lanes × one 32-bit SRAM word (load/shift register) |
| `kernel_feeder` + 8 `kernel_gate` | 1 + 8 × 14 | 306 | Column-0 word register, 2-cycle column skew registers (7 × 2 bytes + start pulses), latched pass cfg, read counters; per gate: element/gap/row counters and state |
| `output_stage` (`mux_director` + 4 `scaler` + 4 `shifter`) | 1 + 4 × 34 + 4 × 9 | 177 | Director 5; per lane: 33-bit scaled value + valid, 8-bit pixel + valid |
| `output_streamer` | 1 | 152 | 3 × 33-bit FIFO, row/word counters, 0–3 byte carry, pending blocks |
| `input_loader` | 1 | 146 | Registered SRAM write ports (kernel and image), 0–3 byte carry, row/column counters, latched N |
| `image_reader` | 1 | 142 | Latched pass cfg, lane-0 counters, delay line for lanes 1–7, registered read and load strobes |
| `controller` | 1 | 64 | State, latched K/M/s/S, issue-side and write-side tile counters, block and in-flight counters, spacing timer |
| SRAM wrappers (`image_sram`, `output_sram`) | 1 + 1 | 3 | Unit select of the port-0/1 read in flight; read-valid flag |
| **Total** | | **5,086** | |

- **TBD (opt1):** post-PnR sequential cell count from `final/metrics.json`. The base run had 4,992.

---

## 7. Verification

| Level | What | Result |
|---|---|---|
| Unit | `tb_pe`, `tb_systolic_array`, `tb_output_stage`, `tb_output_sram`, `tb_output_streamer`, `tb_input_loader`, `tb_input_srams`, `tb_feeders`, `tb_image_reader`, `tb_input_to_array` | All pass |
| System (RTL) | `tb_conv_accel` + `scripts/check.py` on `tests/public` (6 tests) and `tests/mine` (18 tests, 75 jobs, generated by `scripts/gen_tests.sh` with `model/gold.py`) | 24 / 24 tests, 84 jobs |
| Protocol monitor | `tb/tb_top_monitor.v`, run beside `tb_conv_accel` (`scripts/run_tests.sh`) | 0 errors |
| Gate level | `final/nl/conv_accel.nl.v`, public tests (+ team tests) | **TBD (opt1)** |

The team tests (`tests/mine`) cover:
- **Smallest output:** S = 1 (N=16, K=16).
- **Largest values:** N = 64 with K = 2 and K = 16, and all-255 data with M = 255 and s = 31 (largest accumulator, 33-bit scaled value).
- **Narrow last tiles:** S = 8 and 9.
- **Unaligned rows:** N = 61, 62, 63.
- **Short passes:** K = 2 and 3 with narrow tiles.
- **Rounding:** exact halves, every shift, edge scales.
- **Stalls:** 90% `out_ready` stalls, 80% input gaps, and a start delay.
- **Back-to-back jobs:** a 24-job random sweep, without reset.

The protocol monitor checks every cycle that:
- `start_pass` comes only while the feeders are idle;
- each pass produces exactly 16 pixel cycles;
- no write goes into an output half the streamer still owns;
- no PE drains while a valid weight arrives, and no PE gets a weight while it holds a finished sum;
- no end packet reaches a busy `mux_director`;
- there is no X on the datapath.

Bugs planted on purpose to check the tests:

| Planted bug | Caught by |
|---|---|
| Wrong row or word order | Every test |
| No output-half lock | The output-stall test and the monitor |
| Pass spacing 1 cycle too short | The monitor |

---

## 8. Flow Checks and Waivers

| Check | Result (base run) | Submitted run |
|---|---|---|
| Detailed-route DRC | 0 | **TBD (opt1)** |
| KLayout DRC | 0 | **TBD (opt1)** |
| Magic DRC | Run with `MAGIC_DRC_USE_GDS: false` (see waiver) | **TBD (opt1)** |
| Netgen LVS | 0 errors | **TBD (opt1)** |
| Antenna | 0 nets / 0 pins | **TBD (opt1)** |
| XOR | **TBD** | **TBD (opt1)** |
| Setup / hold (typical corner) | 0 / 0 violations | **TBD (opt1)** |

**Waiver: Magic DRC on the macro GDS (`MAGIC_DRC_USE_GDS: false`)**
- **What we saw:** with the macro GDS streamed in, Magic reports 16,405,983 DRC errors.
- **Cause:** they come from the OpenRAM bitcell arrays of the PDK SRAM macros, which use SRAM-specific rules that Magic's standard sky130 deck flags.
- **What we do:** Magic DRC is run on the macro LEF abstracts instead, and the full GDS is checked by KLayout DRC, which is clean.
- **Evidence:** **TBD:** attach the Magic report showing that every error lies inside the four `sky130_sram_*` instances (none in our standard cells or routing), plus the KLayout DRC report of the submitted run.

---

## 9. PPA

- **Time** = cycles of the reference workload × (`CLOCK_PERIOD` − typical setup slack).
- **Energy** = `power__total` × Time.
- **Area** = standard-cell area + macro area.

| Metric | Base controller (run `final`, see `metrics.md`) | Submitted (pass overlap) |
|---|---:|---:|
| Reference-workload cycles | 25,775 | **23,628** |
| Typical setup slack | +9.684 ns | **TBD (opt1)** |
| Time | 369.0 µs | **TBD (opt1)** (≈ 338.3 µs if the slack is unchanged) |
| Standard-cell area | 0.620 mm² | **TBD (opt1)** |
| Macro area | 0.951 mm² | 0.951 mm² |
| Area | 1.571 mm² | **TBD (opt1)** |
| Total power (typical, 24 ns) | 30.81 mW | **TBD (opt1)** |
| Energy | 11.37 µJ | **TBD (opt1)** |

---

## 10. Team Contributions

| Member (name, ID) | Work |
|---|---|
| **TBD** | |
| **TBD** | |
| **TBD** | |
| **TBD** | |

*(Fill in: who designed, coded and tested each block: input side, PE and array, output stage, output SRAM and streamer, controller and integration, flow and documentation.)*
