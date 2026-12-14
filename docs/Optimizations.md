# Optimizations

This file lists the optimizations applied to the design, with the expected gain and the changes they need.
Each module document (`03_output_stage.md`, `subteam_output.md`, ...) points here for the details.

| # | Name | Stage | Clock period | Cycles | Hardware / power |
|---|------|-------|--------------|--------|------------------|
| option 1 | Pass Overlap (start the next pass while the previous one drains) | controller | unchanged | -8.3% on the reference workload (25,775 -> 23,628) | +14 FFs, about +97 generic cells |
| 9 | Fix Scaler (pre-compute rounding + split mult/add) | 2 | 24 -> 20.5 ns | about +1 per job | Low (about 140 FFs), lower power |

*(Add the other optimizations to this table as they are written up.)*

---

## Pass Overlap (option 1)

**Idea**: start the next tile pass while the previous one is still draining, instead of waiting until the previous pass has written all 16 of its pixel cycles.

**Base controller**: the next pass started only after the previous one had written all 16 pixel cycles, about `ml + 39` cycles after the previous start.

**Now**: the next pass starts while the previous one drains.
- The array is free once PE(0,0) drains, at `E + 15`, where `E` is the cycle the previous pass's last weight (column-0 end packet, `k_end0`) leaves `kernel_feeder`.
- Columns 4-7 drain 8 cycles later, at `E + 23`.

**Spacing rule**: `start' >= E + 12` (`since_end >= GAP_END = 10`).
- The new first weight reaches PE(r,c) at `start' + 4 + r + 2c`. That is after the drain of every PE, so no weight is lost and no sum mixes two passes.
- The bound is exact: `tb_top_monitor.v` reports errors at 9 and none at 10.

**Feeders**: they must still be idle at the start (contract 3).
- After a full-width pass they are busy until about `E + 15`, so that is the limit there.
- After a narrow pass they free up early, and the `E + 12` rule is the limit.

**Output stage**: `mux_director` is busy until about `E + 32`. A very short next pass (K = 2 with `sc <= 3`, `ml' = 5`) would need `since_end >= GAP_SHORT = 14`. With the current tile order this never binds, but it is kept as a guard.

**Other controller rules**
- At most 2 passes in flight (`inflight`).
- The output SRAM half of the new block must be free (`br < freed + 2`).
- The write side has its own tile counters `(wbr, wbc)` and `pv`, because the pixels of pass `p` arrive while pass `p+1` is already running.

**Result**: reference workload (N=64 K=3 + N=64 K=16): 25,775 -> 23,628 cycles (-8.3%), for +14 flip-flops and about +97 generic cells. The per-test comparison with the base controller is in `metrics_option1.md`. These numbers were measured before optimization #9; with #9 each job takes about 1 cycle more (see below).

**Verification**: `tb/tb_top_monitor.v` (no weight lost, no passes mixed, no end packet lost, at most 2 passes in flight, no write into a half the streamer owns) plus `tb/tb_conv_accel.v` + `scripts/check.py` on `tests/public` and `tests/mine`.

**Docs**: `05_controller.md` (section "Pass Overlap (option 1)").

---

## 9. Fix Scaler (pre-compute rounding + split mult/add)

**Idea**: compute the rounding number once when the job starts, and split multiply and add into 2 short stages.

**Problem**: in the base design the scaler did `acc * M`, the bias decode (`1 << (s-1)`) and the 33-bit add in one clock cycle. This was the critical path (24 ns).

**Change**
- `controller.v`: new output register `job_bias` (31 bits). On the accept edge it loads `s == 0 ? 0 : 1 << (s-1)`, next to `job_M` and `job_s`. It is stable for the whole job.
- `scaler.v`: the port `cfg_shift` is replaced by `cfg_bias [30:0]`. Stage 1 registers the product (`prod_r <= acc_in * cfg_scale`, `en_s1 <= en`). Stage 2 registers `prod_r + cfg_bias` into `s1_scaled` and forwards `en_s1` to `shifter_en`.
- `output_stage.v`: new input `cfg_bias`, connected to the 4 scalers. The shifter still uses `cfg_shift`.
- `conv_accel.v`: wire `job_bias` from the controller to `output_stage`. The top-level ports do not change.

**Effect on timing**
- The scaler is now 2 cycles, so `pix_valid` arrives 1 cycle later (3 cycles after `scaler_en`). Throughput is unchanged: 16 back-to-back pixel cycles per pass, so the extra cycle is paid once per job.
- Controller logic (`inflight`, pass spacing `GAP_END` / `GAP_SHORT`, 2-pass overlap) follows `pix_valid` and does not change.
- Job time = cycles x period. For a job of about 1000 cycles: 1000 x 24 ns = 24,000 ns before, 1001 x 20.5 ns = about 20,520 ns after (about 15% faster).

**Hardware cost**: 4 x 32 product registers + 4 enable registers + 31 shared bias flip-flops in the controller.

**Verification**
- `tb/tb_scaler.v` (new): checks the 2-cycle latency and the `acc*M + bias` value.
- `tb/tb_output_stage.v`: `cfg_bias` driven from `cfg_shift`; expected output is 2 frames after the input (was 1), with 2 drain cycles (was 1).
- `tb/tb_conv_accel.v`, `tb/tb_top_monitor.v` and the other testbenches need no change. The per-job cycle counts in the expected files go up by about 1.

**Docs updated for this optimization**: `03_output_stage.md`, `subteam_output.md`. Still to update: the controller and top-level docs (new `job_bias` port, `ml' + 23` timing comment) and `design.md`.