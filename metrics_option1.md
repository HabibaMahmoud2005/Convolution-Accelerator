# Option 1 (Pass Overlap): Metrics Compared with the Base Controller

**Base**: the controller of commit `89c924a`, the one measured in [`metrics.md`](metrics.md).
**Option 1**: the current `rtl/controller.v`. The next tile pass starts while the previous one drains.

> The LibreLane flow has **not** been rerun for option 1. The cycle counts below are measured (RTL simulation), but the time and energy reuse the base run's clock and power. Rerun the flow and update the "Option 1" columns from `final/metrics.json`.

---

## 1. What Changed

| | Base | Option 1 |
|---|---|---|
| Next pass starts | After the previous pass has written all 16 of its pixel cycles (≈ `ml + 39` cycles after its start) | ≥ 12 cycles after the previous pass's last weight leaves `kernel_feeder` (its column-0 end packet), and when the feeders are idle |
| Passes in flight | 1 | Up to 2 (one computing, one draining or writing its outputs) |
| Controller | One tile counter; states `WAIT` and `PASS` | Issue-side tile counter and write-side tile counter; one state, `RUN` |
| Changed files | — | `rtl/controller.v`, `rtl/conv_accel.v` (one extra wire, `k_end0`). No change to the feeders, PE, array or output side |

**Why 12 cycles:**
- PE(0,0) drains 15 cycles after the end packet, at E + 15. Columns 4–7 drain 8 cycles later.
- The next pass's first weight reaches PE(r,c) at `start' + 4 + r + 2c`.
- With `start' = E + 12`, every PE gets its first new weight 1 cycle after its drain.
- The monitor proves the bound is exact: with 11 cycles (`GAP_END = 9`) it finds lost or mixed weights, with 12 it finds none.

---

## 2. Reference Workload (Used for the PPA Time and Energy Marks)

Time = cycles × (`CLOCK_PERIOD` − typical setup slack) = cycles × (24 − 9.684) ns = **cycles × 14.316 ns**.

| Job | Base cycles | Option 1 cycles | Change |
|---|---:|---:|---:|
| N=64, K=3 (`p6` job 0) | 5,223 | **4,012** | **−23.2%** |
| N=64, K=16 (`p6` job 1) | 20,552 | **19,616** | **−4.6%** |
| **Total** | **25,775** | **23,628** | **−8.3%** |

| PPA axis | Base | Option 1 (estimate) | Change |
|---|---:|---:|---:|
| Time (cycles × 14.316 ns) | 369.0 µs | **338.3 µs** | −8.3% |
| Energy (30.81 mW × time) | 11.37 µJ | **10.42 µJ** | −8.3% |
| Area (std cells + macros) | 1.5705 mm² | ≈ 1.571 mm² | ≈ +0.03% |

- **Energy:** this assumes the same total power. The same work done in fewer cycles raises the average power a little, so the real energy saving will be slightly below 8.3%.
- **Area:** estimated from the extra logic: +14 flip-flops and +97 generic cells. That is about +0.2% of the standard-cell logic and under 0.05% of the total area with the macros.

### Where the cycles were saved (spacing between two `start_pass` pulses)

| Job | Load | Full-tile pass, base → option 1 | Narrow-tile pass, base → option 1 |
|---|---:|---:|---:|
| N=64, K=3 | 1,028 (same) | 65 → **46** | 60 → **41** |
| N=64, K=16 | 1,089 (same) | 414 → **395** | 354 → **333** |

- Each pass saves about 19–21 cycles.
- The K=3 job gains the most (−23%), because its passes are short (K·L = 36 cycles of weights), so the fixed drain tail was a large share of each pass.
- In the K=16 job each pass streams 384 cycles of weights, so the same 19 cycles is only 4.6%.

---

## 3. Every Test (RTL, `bash scripts/run_tests.sh`)

### Public tests

| Test | Job (`N, K, M, s`) | Base cycles | Option 1 cycles | Change | Status |
|---|---|---:|---:|---:|:---:|
| `p1` | N=16, K=3, M=1, s=0 | 339 | 280 | −17.4% | PASS |
| `p2` | N=20, K=4, M=139, s=18 | 744 | 584 | −21.5% | PASS |
| `p3` | N=32, K=13, M=193, s=22 | 2,798 | 2,638 | −5.7% | PASS |
| `p4` | N=16, K=2, M=176, s=16 | 298 | 240 | −19.5% | PASS |
| `p4` | N=40, K=7, M=155, s=20 | 3,720 | 3,248 | −12.7% | PASS |
| `p4` | N=16, K=3, M=1, s=0 | 339 | 280 | −17.4% | PASS |
| `p5` | N=24, K=5, M=172, s=19 (stalls) | 1,121 | 1,093 | −2.5% | PASS |
| `p6` | N=64, K=3, M=129, s=17 | 5,223 | 4,012 | −23.2% | PASS |
| `p6` | N=64, K=16, M=138, s=22 | 20,552 | 19,616 | −4.6% | PASS |

### All tests

| Set | Jobs | Base cycles | Option 1 cycles | Change |
|---|---:|---:|---:|---:|
| `tests/public` (6 tests) | 9 | 35,134 | 31,991 | −8.9% |
| `tests/mine` (18 tests) | 75 | 429,331 | 406,363 | −5.3% |
| **All** | **84** | **464,465** | **438,354** | **−5.6%** |

- **Best gain:** −29.4%, `e08` N=18 K=2 (many short passes).
- **One job is 0.6% slower:** job 16 of `b02_sweep24` (N=20, K=13). That test has random `out_ready` stalls, and shifting the job's timing changes which cycles the random stalls hit. Jobs without output stalls never get slower.
- **Output stalls:** when stalls limit the output (`p5`), the gain is small, because the output stream is the bottleneck, not the array.

---

## 4. Verification

| Check | Base | Option 1 |
|---|:---:|:---:|
| Tests passing (`check.py`, public + mine, 84 jobs) | 24 / 24 | **24 / 24** |
| Protocol monitor errors (`tb/tb_top_monitor.v`) | 0 | **0** |
| Unit testbenches (10) | all pass | all pass (no unit RTL changed) |
| Yosys synthesis `check` | 0 problems | **0 problems** (same 4 benign "memory → registers" notes) |

### New checks for this change
- **New monitor checks**, all 64 PEs, every cycle:
  - no PE drains while a valid weight is on its `bus_in` (weight lost);
  - no PE gets a valid weight while its director counts (two passes mixed in one sum);
  - no end packet reaches `mux_director` while it is busy (whole pass lost);
  - at most 2 passes in flight.
- **New test** `tests/mine/e08_short_passes`: K = 2 and 3 with 1–4 column last tiles. These give the shortest passes and the tightest spacing.

### Spacing sweep
`GAP_END` is the minimum `since_end` (cycles since the end packet, minus 1) before `start_pass`, measured on 7 tests including `e08`:

| `GAP_END` | Monitor errors | Tests |
|---:|---:|:---:|
| 6 | 79 | 6 / 7 |
| 8 | 75 | 6 / 7 |
| 9 | 48 | 6 / 7 |
| **10 (used)** | **0** | **7 / 7** |

---

## 5. Logic Cost (Yosys Generic Synthesis)

| | Base | Option 1 | Change |
|---|---:|---:|---:|
| `controller` cells | 249 | 337 | +88 |
| `controller` flip-flops | 50 | 64 | +14 |
| Whole design cells | 54,475 | 54,572 | +97 (+0.18%) |
| Whole design flip-flops | 5,072 | 5,086 | +14 (+0.28%) |

---

## 6. To Finish
1. Rerun LibreLane with the same `config.json`.
2. Confirm timing is still clean and check the new typical-corner slack. Time uses `24 − slack`.
3. Replace the estimated Time / Energy / Area values in section 2 with the numbers from `final/metrics.json`.
4. Rerun gate-level simulation on the public tests.
