# conv_accel — Bonus Design: Overlapped Jobs

| | |
| :--- | :--- |
| **Scope** | Everything that differs between the Base build and the Overlapped (bonus) build |
| **Selection** | One preprocessor macro: `OVERLAPPED` (`+define+OVERLAPPED` in `rtl/files_overlapped.f`; `"VERILOG_DEFINES": ["OVERLAPPED"]` in `config/config_overlapped.json`) |
| **RTL files affected** | `rtl/controller.v` only. All 20 files are shared; the top-level ports are identical |
| **Source** | Submitted RTL (`rtl/`, Dec 2026) and the final runs `final/` and `final_overlapped/` |
| **Related** | `03_controller_and_top.md` (Base controller), `01_input_path.md` (loader and memories) |

---

## 1. Motivation

In the Base design, `ready` stays low from job acceptance until the cycle after `done`. While job `k` finishes its last passes and streams its output, `input_loader` is idle and cannot start job `k + 1`. The Overlapped design removes this inter-job load bubble by raising `ready` early, as soon as the input side has a free kernel bank and a free 2 KB image macro, and loading job `k + 1` while job `k` is still running.

External contracts are unchanged:

- Each job keeps its own latched configuration `(K, M, s, bias, S, nb_m1, last_sz, base_unit, k_bank)`.
- Outputs leave strictly in job order. No pixel of job `k + 1` is computed until job `k`'s `done`.
- Every job ends with its own 1-cycle `done` pulse.

---

## 2. Edit Inventory

### 2.1 Files

| File | Change |
| :--- | :--- |
| `rtl/files_overlapped.f` | Same 20 files as `files.f`, plus `+define+OVERLAPPED` |
| `config/config_overlapped.json` | `VERILOG_DEFINES: ["OVERLAPPED"]`; 11.0 ns clock; own `final_overlapped/` run |
| `rtl/controller.v` | All `ifdef OVERLAPPED` code (table below) |
| All other RTL | **No `ifdef`**. They already carry the ports the bonus needs (`base_unit`, `k_bank`, `allow_second_unit` on `input_loader`; `cfg_base_unit` on `image_reader`; `cfg_k_bank` on `kernel_feeder`). In Base the controller ties these to constants and synthesis folds them away |

### 2.2 `controller.v`: Base against Overlapped

| Item | Base (default) | Overlapped |
| :--- | :--- | :--- |
| `load_base_unit` | `1'b0` | `(run_state == RS_IDLE) ? 0 : next_base_unit` |
| `load_k_bank` | `1'b0` | `(run_state == RS_IDLE) ? 0 : ~pass_k_bank` |
| `allow_second_unit` | `img_allow`: registered ring write grant (`ring_ok && !ir_rd_busy && !start_pass && !can_start`) | `load_for_run ? 1 : pend_second_free` |
| `load_for_run` | constant `1` | register: 1 if the loader is filling the **running** job, 0 if filling the **pending** job |
| `accept_to_run` | `accept` | `accept && ((run_state == RS_IDLE) \|\| (done && !pend_valid))` |
| `accept_to_pend` | `0` | `accept && !accept_to_run` |
| `promote_pend` | `0` | `done && pend_valid` |
| `nxt_ready` | `!nxt_load_active && (nxt_run_state == RS_IDLE)` | `!nxt_load_active && ((nxt_run_state == RS_IDLE) \|\| (!nxt_pend_valid && !accept_to_run && !promote_pend && next_unit_free))` |
| Pending slot `pend_*` | omitted | 1-deep slot (section 5) |
| `ir_reads_first` | omitted | tracks whether the pass inside `image_reader` may still read the running job's first unit |
| Image buffer | one 2 KB macro as a 32-row ring; `img_allow` write grant, `rows_written` early issue (`03_controller_and_top.md`, section 3.4) | two 2 KB macros as dynamic ping-pong units (section 3.2); the ring grant is not used |

---

## 3. Memory Partitioning (One Extra Macro over Base)

The Overlapped build places **6 KB in 4 macros** (Base: 4 KB in 3 macros). The one extra macro is the second 2 KB image macro `u_isram.u_sram1` (+0.2845 mm²), which lets job `k + 1` preload while job `k` still reads its own rows. The kernel needs no extra macro: its 1 KB macro is split into two banks.

### 3.1 Dual-bank `kernel_sram`

The largest kernel (`K = 16`) is 64 words, so the 256-word macro holds two banks:

| Bank | Words | Address |
| :---: | :--- | :--- |
| 0 | 0..63 | `{1'b0, 1'b0, word[5:0]}` |
| 1 | 64..127 | `{1'b0, 1'b1, word[5:0]}` |

Each job flips `load_k_bank = ~pass_k_bank`, so the loader writes job `k + 1`'s kernel into the inactive bank through port 0 while `kernel_feeder` reads job `k`'s kernel from the active bank through port 1.

### 3.2 Dynamic ping-pong `image_sram`

Image row `r` maps to macro `phys_unit = base_unit ^ r[5]` in both the loader (writes) and the reader (reads). Which macro is free depends on the running job's size:

| Running job | Usage | Next job's `next_base_unit` |
| :--- | :--- | :--- |
| `N ≤ 32` (`run_two_units = 0`) | Only `pass_base_unit` | `~pass_base_unit`: the other macro is free as soon as the running job finished loading |
| `N > 32` (`run_two_units = 1`) | `pass_base_unit` (rows 0..31) and `~pass_base_unit` (rows 32..N−1) | `pass_base_unit`: tiles issue top to bottom, so once `br ≥ 4` (rows ≥ 32) and no in-flight pass still reads rows < 32, the first macro is permanently free for the rest of the job |

```verilog
wire next_base_unit = run_two_units ? pass_base_unit : ~pass_base_unit;
wire next_unit_free = next_base_unit ? !run_uses_u1 : !run_uses_u0;
```

---

## 4. Hazard Prevention

A pending job with `N > 32` may reach row 32 while the running job still reads the macro that row 32 would overwrite. The controller tracks physical ownership every cycle:

```verilog
wire run_needs_first  = run_valid &&
                        ((!issued_all && (br < 3'd4)) ||
                         (ir_busy && ir_reads_first) ||
                         (start_pass && (br < 3'd4)));
wire run_needs_second = run_valid && run_two_units &&
                        (!issued_all || ir_busy || start_pass);
wire run_uses_u0 = pass_base_unit ? run_needs_second : run_needs_first;
wire run_uses_u1 = pass_base_unit ? run_needs_first  : run_needs_second;
wire pend_second_free    = (~pend_base_unit) ? !run_uses_u1 : !run_uses_u0;
assign allow_second_unit = load_for_run ? 1'b1 : pend_second_free;
```

- `input_loader` computes `stall_second = (state == ST_IMAGE) && cur_row[5] && !allow_second_unit`. When set, it lowers `in_ready` just before writing row 32. The input stream simply waits; no data is lost.
- In the cycle the running job completes its last access to that macro, `allow_second_unit` rises and the loader resumes with rows 32..N−1.
- `tb_top_monitor` rules 5a/5b/5c assert that no `image_sram` unit and no `kernel_sram` bank sees a simultaneous read and write in any cycle of any test (0 violations).

---

## 5. Pending Job Slot and Zero-Bubble Promotion

The controller adds a 1-deep slot: `pend_valid`, `pend_K`, `pend_M`, `pend_shift`, `pend_bias`, `pend_size`, `pend_nb_m1`, `pend_last_sz`, `pend_base_unit`, `pend_two_units`, `pend_k_bank`, `pend_u0_ready`, `pend_u1_ready`, plus `load_for_run` and `ir_reads_first`.

| Step | What happens |
| :--- | :--- |
| 1. Early accept | `ready` rises while the running job is still active. `start && ready` becomes `accept_to_pend`: `cfg_*` latch into `pend_*`, `load_active = 1`, `load_for_run = 0`, and the loader begins preloading into `(load_base_unit, load_k_bank)` |
| 2. Concurrent progress | While job `k` runs and flushes, `first_unit_done` and `load_done` set `pend_u0_ready` and `pend_u1_ready` |
| 3. Promotion | On the edge of job `k`'s `done`, `promote_pend` copies all `pend_*` into the active registers (`job_K`, `job_M`, `job_s`, `job_bias`, `out_size`, `nb_m1`, `last_sz`, `pass_base_unit`, `pass_k_bank`, `run_two_units`, ready flags), resets the cursors and sets `run_state = RS_RUN`. If the loader is still finishing job `k + 1`'s second unit, `load_for_run` flips to 1 seamlessly |
| 4. Zero-bubble start | If `pend_u0_ready` is already set, job `k + 1` can issue its first `start_pass` in the cycle after job `k`'s `done`, hiding the kernel and first-32-rows load latency |

`ready` (Overlapped) rises when no load is in progress and either the compute slot is idle, or no job is pending and the next image unit is free.

---

## 6. Worked Case: reference job `p6`

Job 0 (`N = 64`, `K = 3`) occupies both image macros. Job 1 (`N = 64`, `K = 16`) preloads its 64-word kernel into the inactive kernel bank and its first 32 image rows (512 words) into the macro that job 0 releases once it reaches `br ≥ 4`, while job 0 is still computing rows 32..63. The batch finishes **1,533 cycles (−7.2 %) earlier** than in Base (19,674 vs 21,207 batch cycles, section 8), with zero memory conflicts.

---

## 7. Hardware Cost

| Aspect | Base | Overlapped | Delta |
| :--- | :--- | :--- | :--- |
| Flip-flops (Yosys `stat.rpt`) | 5,458 | 5,544 | +86 (+1.6%): +74 in `controller` (`pend_*` and unit/bank state), +12 in loader, reader, feeder and SRAM wrappers |
| SRAM macros / capacity | 3 / 4 KB | 4 / 6 KB | +1 macro (+2 KB): second image macro; kernel is 2 banks in the same 1 KB macro |
| Macro area | 0.6660 mm² | 0.9505 mm² | +0.2845 mm² |
| Std-cell area | 0.5119 mm² | 0.5152 mm² | +0.0033 mm² |
| PPA area (std-cell + macros) | 1.1778 mm² | 1.4657 mm² | +0.2879 mm² (+24.4%) |
| Total power (typical) | 11.27 mW | 77.87 mW | ×6.9 |
| Clock period target / effective | 9.5 ns / 8.716 ns | 11.0 ns / 9.630 ns | the Overlapped build was closed at a more relaxed clock |
| Signoff | all clean | all clean | – |

Values are from `final/metrics.json` and `final_overlapped/metrics.json`. The Overlapped power figure (77.87 mW) comes from vectorless activity propagation in OpenSTA; the design notes attribute the high estimate to the active-mode pending-job control paths and dual-bank preload logic, not to any area increase.

---

## 8. Measured Benefit (Batch Cycles)

Batch cycles run from the first job acceptance (`start && ready` of job 0) to the last job's `done` (final builds `final/` and `final_overlapped/`):

| Batch test | Jobs | Base | Overlapped | Saved | Change |
| :--- | :--- | ---: | ---: | ---: | ---: |
| `p4` (public) | 3 | 3,294 | 3,011 | 283 | −8.6% |
| `p6` (public reference) | 2 | 21,207 | 19,674 | 1,533 | −7.2% |
| `b01_big_small` | 5 | 24,078 | 22,438 | 1,640 | −6.8% |
| `e08_short_passes` | 8 | 2,950 | 2,216 | 734 | −24.9% |
| `r02_all_shifts` | 11 | 5,455 | 4,549 | 906 | −16.6% |
| `r03_scales` | 6 | 1,631 | 1,304 | 327 | −20.0% |

The gain is largest for batches of small jobs, where load latency dominates. The per-job cycle counts in `metrics.md` use a different convention and are not directly comparable with this table.

---

## 9. Verification

| Check | Result |
| :--- | :--- |
| Overlapped RTL regression with protocol monitor | 147/147 PASS, 0 monitor errors, including zero SRAM unit/bank conflict violations |
| Overlapped GLS (post-layout netlist) | 147/147 PASS, cycle-exact with RTL |
| Stress | `s04_ready_1cyc` (job requests held right at `ready`), `e08_short_passes`, `r02_all_shifts`, `r03_scales`, mixed-size `b01_big_small` |

---

## 10. Limits

- Only **one** pending job can be preloaded (1-deep slot).
- A pending job with `N > 32` stalls its input stream before row 32 until the running job releases the macro. This preserves correctness at the cost of that job's load latency.
- Compute of job `k + 1` never starts before job `k`'s `done`; overlap hides **loading**, not computation.