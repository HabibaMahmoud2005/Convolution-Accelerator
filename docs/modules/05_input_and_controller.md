# 05 — Controller (`rtl/controller.v`) and Top Level (`rtl/conv_accel.v`)

- **Role**: The job FSM. It drives `ready`/`done`, starts the loader, starts one pass per 8×8 output tile, turns the `output_stage` pixel stream into `output_sram` writes, and hands finished blocks to the `output_streamer`.
- **Status**: Implemented and tested. All 6 public tests and 18 team tests (`tests/mine`, 75 jobs) pass, with 0 protocol-monitor errors. Passes overlap (option 1, see below); the cycles are compared with the base controller in [`metrics_option1.md`](../../metrics_option1.md).
- The input side (loader, SRAMs, feeders, `image_reader`) is described in [`docs/tasks/subteam_input.md`](../tasks/subteam_input.md).

## States

| State | What happens | Leaves when |
|---|---|---|
| `ST_IDLE` | `ready = 1` | `start && ready` (accept): latch `K`, `M`, `s`, `S = N-K+1`; `start_load` on the **same edge** (the loader samples `cfg_*` there) |
| `ST_LOAD` | `input_loader` fills the kernel and image SRAMs | `load_done` |
| `ST_RUN` | Two sides walk the tiles in the same order. **Issue side** `(br, bc)`: `start_pass` (registered, 1 cycle) when the feeders are idle, `br < freed + 2`, at most 2 passes are in flight and the pass spacing rule holds. **Write side** `(wbr, wbc)`: counts the 16 `pix_valid` cycles of each pass and writes them to `output_sram` | 16th pixel cycle of the last tile → `ST_FLUSH` |
| `ST_FLUSH` | Streamer sends the last block | `last_sent` → `done` (1 cycle) → `ST_IDLE` |

- `ready` is a flop that resets to 0, so it is 0 during reset as the testbench requires. After reset it is 1 only in `ST_IDLE`, so jobs never overlap (base design).
- `done = (state == ST_FLUSH) && last_sent`. `last_sent` comes the cycle after the last output word transfer, so `done` comes after that word, as the spec requires.

## Tile Order and Per-Pass Configuration

- Tiles are taken in `passes(0)` order, `br` outer and `bc` inner, with `nb = ceil(S/8)`.
- Tile `(br, bc)` has `R0 = 8br`, `C0 = 8bc`, `sr = min(8, S-8br)` and `sc = min(8, S-8bc)`.
- These values come from registers only, so they are stable around `start_pass`. Both `image_reader` and `kernel_feeder` latch them on `start_pass`. `kernel_feeder.cfg_gap` is `image_reader.pass_gap`.
- **Output block `br`** = output rows `8br .. 8br+sr-1` = every tile of tile row `br`. It uses output SRAM half `br % 2`.
  - Its first pass starts only after the streamer has released block `br-2`: `freed` counts the `blk_done` pulses of the job.
  - This is the only place where `out_ready` back-pressure stops compute, and it acts before a pass starts. Once a pass starts, nothing stalls.

## Output Writes (Pixel Order of `output_stage`)

`pv` counts the 16 `pix_valid` cycles of one pass. The write side has its own tile counters `(wbr, wbc)`, because the pixels of pass `p` arrive while pass `p+1` is already running:

| `pv` | Tile columns | Tile row | `output_sram` write |
|---|---|---|---|
| 0..7 | 0..3 (lane `k` = column `3-k`) | `7-pv` | `row = {wbr[0], ~pv[2:0]}`, `word = {wbc, 0}` |
| 8..15 | 4..7 (lane `k` = column `7-k`) | `15-pv` | `row = {wbr[0], ~pv[2:0]}`, `word = {wbc, 1}` |

- `wr_byte_en[b] = (4*pv[3] + b < sc)`. Tile rows `>= sr` are not written.
- `blk_push` is raised together with the 16th write of the last tile of a block. The streamer allows this.

## Top-Level Wiring Notes (`conv_accel.v`)

- `systolic_array.bus_out` has array column 0 in `[23:0]`, but `output_stage.down_pass` expects it in `[191:168]` (its "col 1"). The 24-bit lanes are reversed between the two.
- These inputs are tied off:

  | Input | Value |
  |---|---|
  | `systolic_array.pipe_en` | `1` |
  | `row_feeder.ld*_skip` | `0` |
  | SRAM `wr_mask` | `4'hF` |

- `output_stage` uses the latched `M` and `s`, because the testbench changes `cfg_*` right after the accept.

## Verification

| Testbench / script | Checks |
|---|---|
| `tb/tb_conv_accel.v` + `scripts/check.py` | Course testbench: output words, `done` timing and interface rules, against `model/gold.py` |
| `tb/tb_top_monitor.v` | Second top module that watches `tb_conv_accel.dut` every cycle. It checks that:<br>• `start_pass` comes only while the feeders are idle, with at most 2 passes in flight;<br>• each pass has exactly 16 pixel cycles;<br>• pass overlap is clean: no PE drains while a valid weight arrives, no PE gets a weight while it holds a finished sum, no end packet reaches `mux_director` while it is busy;<br>• nothing is written into a half the streamer still owns;<br>• at most 2 blocks are pending;<br>• the counts of passes, blocks and writes per job are right;<br>• there is no SRAM read during the load;<br>• there is no X on `x_in`/`w_in`/`bus_out`/pixels/`out_data` or on the handshakes. |
| `scripts/gen_tests.sh` | Writes `tests/mine` (see the list below) |
| `scripts/run_tests.sh` | Compiles `rtl/files.f` with both testbenches, runs every test and fails on any `check.py` failure or monitor error |

The tests in `tests/mine` cover:
- **Smallest output:** `S = 1` (N=16, K=16).
- **Largest values:** N=64 with K=2 (63×63 output) and K=16 with all-255 data, `M=255`, `s=31`. This is the biggest accumulator and exercises the 33-bit scaled value.
- **Tile edges:** `S = 8` and `S = 9` (the second gives a 1-wide last tile).
- **Short passes:** K = 2 and 3 with 1–4 column last tiles (`e08`), the tightest cases for the pass spacing.
- **Unaligned rows:** N = 61, 62, 63 (`N % 4 ≠ 0`).
- **Rounding:** exact halves, every shift from 0 to 31, scales 1/2/127/128/254/255, `s = 0` without rounding.
- **Stalls:**
  - 90% `out_ready` stalls, so the output halves fill and passes must wait.
  - 80% input gaps.
  - Both kinds of stall together with a start delay.
  - One job right after another.
- **Back-to-back jobs:** a 5-job big/small mix, and a 24-job sweep with random sizes, data and stalls, all without reset.

```bash
bash scripts/gen_tests.sh            # (re)writes tests/mine
bash scripts/run_tests.sh            # tests/public + tests/mine, about 50 s
```

## Pass Overlap (option 1)

- **Base controller:** the next pass started only after the previous one had written all 16 of its pixel cycles, about `ml + 39` cycles after the previous start.
- **Now:** the next pass starts while the previous one drains.
  - The array is free once PE(0,0) drains, at `E + 15`, where `E` is the cycle the previous pass's last weight (column-0 end packet, `k_end0`) leaves `kernel_feeder`.
  - Columns 4–7 drain 8 cycles later, at `E + 23`.
- **Spacing rule:** `start' >= E + 12` (`since_end >= GAP_END = 10`).
  - The new first weight reaches PE(r,c) at `start' + 4 + r + 2c`.
  - That is after the drain of every PE, so no weight is lost and no sum mixes two passes.
  - The bound is exact: the monitor reports errors at 9 and none at 10.
- **Feeders:** the feeders must still be idle at the start (contract 3).
  - After a full-width pass they are busy until about `E + 15`, so that is the limit there.
  - After a narrow pass they free up early, and the `E + 12` rule is the limit.
- **Output stage:** `mux_director` is busy until about `E + 32`. A very short next pass (K = 2 with `sc <= 3`, `ml' = 5`) would need `since_end >= GAP_SHORT = 14`. With the current tile order this never binds, but it is kept as a guard.
- **Result:** reference workload (N=64 K=3 + N=64 K=16): 25,775 → 23,628 cycles (−8.3%), for +14 flip-flops and about +97 generic cells.
