# Optimization Plan: `conv_accel`

## 1. Objective

The goal is to reduce the total execution time of the accelerator while keeping area and power under control:

**Total Time = Cycles × Effective Clock Period**

Each optimization below targets one of three levers: fewer cycles, a shorter clock period, or lower power. The plan is organized by lever and delivered in stages. Expected gains are estimates from analysis of the baseline and will be confirmed against measured results (see Section 6).

**Baseline (public tests p1 to p6, 9 jobs):**

| Metric | Baseline |
| :--- | ---: |
| Total cycles | 35,134 |
| Clock period | 24.0 ns |
| Total time | ~843 µs |
| Dominant power consumers | Flip-flops, SRAMs, clock network |

---

## 2. Plan Summary

| ID | Optimization | Lever | Expected Benefit | Stage |
| :-: | :--- | :--- | :--- | :---: |
| O1 | Pass overlap | Cycles | ~7% fewer cycles | 2 |
| O2 | Early start for large images ($N > 32$) | Cycles | ~3% on average, up to ~10% at $N = 64$ | 2 |
| O3 | Zero-bubble pass scheduling | Cycles | ~2% fewer cycles | 2 |
| O4 | Bottom-row aggregation | Cycles | ~8% fewer cycles, largest gain when the last tile row is thin | 2b |
| O5 | Two-stage scaler with precomputed rounding | Clock | 24 ns toward ~20 ns | 2 |
| O6 | Precomputed input-loader constants | Clock | ~20 ns toward ~19.5 ns | 2 |
| O7 | Registered SRAM interfaces and pipeline cuts | Clock | Removes the control paths feeding SRAM pins and PE row 0 | 2 to 3 |
| O8 | Carry-save multiplier/MAC trees with fast prefix adders | Clock, area | Toward the SRAM-limited ~16 ns without a deeper PE pipeline | 3 |
| O9 | Clock gating and idle SRAM port gating | Power | Lower flip-flop, clock-tree and SRAM power | 2 to 3 |
| O10 | Multi-job overlap (bonus design) | Cycles | ~3% on average, more on multi-job tests | 2b |
| O11 | Floorplan and LibreLane tuning | Clock, area | Smaller die and further clock improvement | 4 |

---

## 3. Cycle Reduction

**O1. Pass overlap.** Start feeding the next pass while the previous pass is still draining from the array, instead of waiting for it to finish. The start point will be set to the earliest value that the protocol monitor shows to be safe.

**O2. Early start for large images.** For $N > 32$, begin computing on the first image memory unit as soon as it is full, while the second unit is still loading.

**O3. Zero-bubble pass scheduling.** Remove the idle cycles between consecutive passes by releasing the next pass as soon as the first stage of the pipeline is free.

**O4. Bottom-row aggregation.** When the bottom tile row is thin (height 1 to 4), pack several such tiles into one pass across all PE rows instead of running several nearly empty passes.

**O10. Multi-job overlap (bonus design, `OVERLAPPED`).** Preload the next job's kernel and image into the free kernel bank and image unit while the current job finishes.

---

## 4. Clock Period

The baseline critical paths, from slowest to fastest, determine the order of work:

| Rank | Block | Baseline path | Plan |
| :-: | :--- | ---: | :--- |
| 1 | Scaler | 23.1 ns | O5 |
| 2 | Input loader | 22.7 ns | O6 |
| 3 | Kernel gate / feeder and output streamer | 19.2 ns | O7 |
| 4 | PE multiply and accumulate | 18.2 ns | O8 |
| 5 | SRAM macro | ~15.7 ns | Floor, not addressable in RTL |

The scaler and input loader must be fixed first. Improving the PE alone will not shorten the clock until they are addressed.

**O5. Two-stage scaler.** Compute the rounding constant once per job and split the multiply and add into two registered stages.

**O6. Precomputed input-loader constants.** Latch row and byte-mask constants when a load starts, so the per-cycle subtraction is removed from the `in_ready` path.

**O7. Registered interfaces and pipeline cuts.** Drive SRAM address and enable pins directly from flip-flops, register the kernel gate request, and add short registers on the output path where a single stage limits the clock. Hold-delay cells on the inputs will be used where hold closure requires them.

**O8. Fast arithmetic trees.** Replace the `*` and `+` operators in the PE and scaler with carry-save (Dadda) trees followed by a prefix adder. This targets the same speedup as PE pipelining without the extra flip-flops.

---

## 5. Power and Area

**O9. Clock and port gating.**
- Gate the clocks of data registers (PE accumulators and rows, feeders, scaler, shifter, output stream) with a single level of clock gates, so clock tree synthesis and hold closure stay simple.
- Gate SRAM port clocks and chip selects so idle ports do not toggle.
- Operand isolation will be used only where clock gating does not already hold the registers, since gating both adds logic and delay for no extra benefit.

**O11. Floorplan and configuration tuning.** Place SRAMs closer to their consumers, reduce the die area, and tune the LibreLane configuration. Only configuration keys permitted by the project FAQ will be used.

---

## 6. Staged Roadmap and Expected Results

| Stage | Scope | Cycles | Clock | Time | Speedup |
| :--- | :--- | ---: | ---: | ---: | ---: |
| Baseline | Current design | 35,134 | 24.0 ns | ~843 µs | 1.00× |
| Stage 2 | O1 to O6, O9 (port gating), O10 | ~26,950 (−23%) | ~19 ns | ~512 µs | ~1.65× |
| Stage 3 | O7, O8, O9 (clock gating) | ~27,000 | ~16 ns | ~432 µs | ~1.95× |
| Stage 4 | O11 | ~27,000 | ~15 ns | ~405 µs | ~2.08× |

These are planning targets. The effective clock period is `CLOCK_PERIOD − setup slack` at the typical corner, so the clock achieved in practice depends on how closely `CLOCK_PERIOD` is set to what the design can meet.

---

## 7. Verification and Success Criteria

Each optimization is accepted only when:

1. The affected unit testbenches pass.
2. The full-design tests (`tests/public`, `tests/mine`) pass in both the base and overlapped configurations, with no errors from the protocol monitor (`tb_top_monitor`).
3. The LibreLane run is clean: Magic and KLayout DRC, LVS, antenna and XOR all 0, and setup and hold violations 0 at the typical corner.
4. Gate-level simulation of the packaged netlist passes.

Measured cycles, effective clock period, power, area and energy are recorded per run in `results/tuning_log.md` and reported with `make metrics` and `make metrics-ovl`. Results from those reports replace the estimates in this plan.

---

## 8. Out of Scope

| Item | Reason |
| :--- | :--- |
| Column aggregation | Complexity is too high for the additional gain |
| Row scan mode | Conflicts with the double-buffered output memory |
| Skipping empty columns on narrow tiles | Small gain (~0.5%), not planned |