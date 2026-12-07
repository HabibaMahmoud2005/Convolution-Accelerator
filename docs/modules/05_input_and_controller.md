# 05 — Controller (`rtl/controller.v`) and Top Level (`rtl/conv_accel.v`)

- **Role**: The job FSM. It drives `ready`/`done`, starts the loader, starts one pass per 8×8 output tile, turns the `output_stage` pixel stream into `output_sram` writes, and hands finished blocks to the `output_streamer`.
- **Status**: Implemented and tested. All 6 public tests and 17 team tests (`tests/mine`, 67 jobs) pass, with 0 protocol-monitor errors.
- The input side (loader, SRAMs, feeders, `image_reader`) is described in [`docs/tasks/subteam_input.md`](../tasks/subteam_input.md).

## States

| State | What happens | Leaves when |
|---|---|---|
| `ST_IDLE` | `ready = 1` | `start && ready` (accept): latch `K`, `M`, `s`, `S = N-K+1`; `start_load` on the **same edge** (the loader samples `cfg_*` there) |
| `ST_LOAD` | `input_loader` fills the kernel and image SRAMs | `load_done` |
| `ST_WAIT` | Wait until the next pass may start | `!image_reader.busy && !kernel_feeder.busy && br < freed + 2` → `start_pass` (registered, 1 cycle) |
| `ST_PASS` | Pass running (no stalls, Option B); counts the 16 `pix_valid` cycles and writes them to `output_sram` | 16th pixel cycle → next tile (`ST_WAIT`) or, after the last tile, `ST_FLUSH` |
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

`pv` counts the 16 `pix_valid` cycles of one pass:

| `pv` | Tile columns | Tile row | `output_sram` write |
|---|---|---|---|
| 0..7 | 0..3 (lane `k` = column `3-k`) | `7-pv` | `row = {br[0], ~pv[2:0]}`, `word = {bc, 0}` |
| 8..15 | 4..7 (lane `k` = column `7-k`) | `15-pv` | `row = {br[0], ~pv[2:0]}`, `word = {bc, 1}` |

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
| `tb/tb_top_monitor.v` | Second top module that watches `tb_conv_accel.dut` every cycle. It checks that:<br>• `start_pass` comes only while the feeders are idle;<br>• each pass has exactly 16 pixel cycles;<br>• nothing is written into a half the streamer still owns;<br>• at most 2 blocks are pending;<br>• the counts of passes, blocks and writes per job are right;<br>• there is no SRAM read during the load;<br>• there is no X on `x_in`/`w_in`/`bus_out`/pixels/`out_data` or on the handshakes. |
| `scripts/gen_tests.sh` | Writes `tests/mine` (see the list below) |
| `scripts/run_tests.sh` | Compiles `rtl/files.f` with both testbenches, runs every test and fails on any `check.py` failure or monitor error |

The tests in `tests/mine` cover:
- **Smallest output:** `S = 1` (N=16, K=16).
- **Largest values:** N=64 with K=2 (63×63 output) and K=16 with all-255 data, `M=255`, `s=31`. This is the biggest accumulator and exercises the 33-bit scaled value.
- **Tile edges:** `S = 8` and `S = 9` (the second gives a 1-wide last tile).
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

## Possible Improvement (after the base flow is clean)

- Today the next pass starts only after the previous pass has written all 16 of its pixel cycles, about `ml + 39` cycles after its own start.
- The PE drain timing would let the next pass's first weight enter much earlier. Overlapping passes like this saves roughly 20–30 cycles per pass.
- It needs a check that no new kernel packet reaches a PE in its drain cycle, and that `mux_director` has returned to idle before the next end packet arrives.
