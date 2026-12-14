# Optimizations

Cycle optimizations applied to the accelerator, each with its code changes and results.

---

## Option 1: Overlap a Pass's Drain with the Next Pass

**Commit**: `7af8996`. **Measured gain**: reference workload (N=64 K=3 + N=64 K=16) 25,775 → 23,628 cycles (**−8.3%**). Full numbers are in [`metrics_option1.md`](metrics_option1.md).

### Idea
- **Before:** the next tile pass started only after the previous pass had written all 16 of its output pixel cycles, about `ml + 39` cycles after the previous start.
  - The array and the feeders are free much earlier than that. PE(0,0) drains 15 cycles after the pass's last weight enters the array.
  - So each pass wasted about 19–21 cycles waiting for the output stage.
- **Now:** the next pass starts while the previous one is still draining and writing its outputs.
- **Gain per pass:** K=3 passes go from 65 to 46 cycles, K=16 passes from 414 to 395.

### Code changes

#### `rtl/controller.v` (main change)

1. **States `ST_WAIT` + `ST_PASS` replaced by one state, `ST_RUN`.**
   - It contains two independent sides that walk the tiles in the same order.
   - **Issue side** (`br`, `bc`, `issued_all`): starts passes.
     - `br`/`bc` advance at the end of the `start_pass` cycle, after the feeders have latched the tile config.
   - **Write side** (`wbr`, `wbc`, `pv`): counts the 16 `pix_valid` cycles of each pass and writes them to `output_sram`.
     - It needs its own tile counters because the pixels of pass `p` arrive while pass `p+1` is already running.
     - All write signals now use `wbr`/`wbc` and their sizes `w_rows`/`w_cols`, not the issue-side `br`/`bc`. This covers `out_wr_row`, `out_wr_word`, `out_wr_byte_en`, `out_wr_en` and `blk_push`.
     - `ST_RUN → ST_FLUSH` after the 16th pixel cycle of the last tile, on the write side.

2. **New start condition** (`can_start`). A pass starts when all of these hold:

   | Condition | Why |
   |---|---|
   | `!ir_busy && !kf_busy` | Feeder contract (unchanged): `start_pass` clears their pipelines |
   | `half_free` | Output SRAM ping-pong (unchanged) |
   | `inflight != 2` | At most 2 passes in flight: one computing, one draining or writing |
   | `gap_ok`: `since_end >= GAP_END` | New spacing rule, see 3 |
   | `!start_pass` | No two starts in back-to-back cycles, because `br`/`bc` advance one cycle after the start |

3. **Spacing timer `since_end`** (5 bits, saturates at 31).
   - It resets on `k_end0`, the cycle the previous pass's last weight (its column-0 end packet) leaves `kernel_feeder`. Call that cycle `E`.
   - `GAP_END = 10` gives `start' >= E + 12`. The first new weight then reaches PE(r,c) at `start' + 4 + r + 2c`.
   - That is right after every PE's drain: cols 0–3 drain at `E + 15`, cols 4–7 at `E + 23`. So no weight is dropped and no sum mixes two passes.
   - **Why "feeders idle" alone is not enough:**
     - After a narrow pass (few active columns), the feeders go idle long before the array drains.
     - The drain time does not depend on the tile width.
     - The first version used only "feeders idle" and failed for this reason.
   - `GAP_SHORT = 14` is used instead when the next pass is very short (K=2, `sc <= 3`, `ml = 5`). It keeps that pass's end packet from reaching `mux_director` before the director returns to idle (about `E + 32`).
     - With the current tile order it never applies: a short pass always follows a full-width pass, whose feeders stay busy until about `E + 15`. It is kept as a guard.

4. **New registers:** `issued_all`, `inflight` (2 bits), `wbr`, `wbc`, `since_end`, plus the two parameters `GAP_END` and `GAP_SHORT`.
5. **New input port:** `k_end0`.

#### `rtl/conv_accel.v`
- New wire `k_end0 = (w_in[23:16] == 8'hFF) && w_in[15] && w_in[14]`. This is the column-0 kernel packet with `valid = 1` and `end = 1`.
- `k_end0` is connected to the controller.
- No other module changed: the feeders, `image_reader`, PE, array, output stage, output SRAM and streamer are all as before.

#### `tb/tb_top_monitor.v`
- **Rule replaced:** the "one pass at a time" rule is replaced by "at most 2 passes in flight", and `pix_valid` is allowed only while a pass is in flight.
- **New overlap checks**, on all 64 PEs, every cycle:
  - **Weight lost:** a PE drains (`drain_now`) while a valid weight is on its `bus_in`.
  - **Passes mixed:** a PE receives a valid weight while its director is counting, so it is still holding a finished sum.
  - **Pass lost:** an end packet reaches `mux_director` while it is still busy.

#### `scripts/gen_tests.sh` and `tests/mine/e08_short_passes`
- **New test** with 8 jobs: K = 2 and 3, with 1–4 column last tiles.
- These are the shortest passes and the tightest spacing cases.

#### Docs
- **`docs/modules/05_input_and_controller.md`:** the state table, the write mapping (`wbr`/`wbc`) and a new "Pass Overlap" section.
- **`docs/tasks/integration_and_control.md`:** the controller summary.

### Verification
- **Tests:** 24/24 pass (6 public + 18 team tests, 84 jobs), with 0 protocol-monitor errors.
- **No false alarms:** the new monitor checks were first run against the base controller and reported no errors.
- **Spacing sweep:** the monitor reports lost or mixed weights at `GAP_END = 9` and none at `10`, which matches the timing calculation.
- **Synthesis:** yosys `check` reports 0 problems.
- **Cost:** +14 flip-flops and +97 generic cells (+0.2% of the logic).

### Still to do
- Rerun LibreLane with the same `config.json` and confirm timing is clean.
- Replace the estimated time, energy and area in `metrics_option1.md` with the values from `final/metrics.json`.
- Rerun gate-level simulation on the public tests.

---

## Possible Next Optimizations (not implemented)

| Option | Idea | Est. gain on the reference workload | Cost |
|---|---|---:|---|
| 2: merge leftover rows | One pass computes the last, partial output row for several column windows: each PE row gets its own column offset (simulator `agg` mode). For N=64 K=16 this replaces 6 passes of 414 cycles with 1 | ≈ −8% | Per-row addressing in `image_reader`; a new write mapping in the controller |
| 3: overlap load and compute | Start passes that read only SRAM unit 0 (rows 0–31) while the loader fills unit 1 (rows 32–63) | ≈ −4% | `image_sram` must allow a write to one unit and a port-A read of the other in the same cycle |
