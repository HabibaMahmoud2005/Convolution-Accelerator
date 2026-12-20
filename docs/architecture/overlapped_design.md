# Overlapped-Jobs Bonus Architecture — `conv_accel` (`+define+OVERLAPPED`)

**Build target**: Bonus version (`rtl/files_overlapped.f`, `config/config_overlapped.json`, `final_overlapped/`).  
**Selection mechanism**: Single Verilog preprocessor macro `OVERLAPPED` (`+define+OVERLAPPED` in `rtl/files_overlapped.f`; `"VERILOG_DEFINES": ["OVERLAPPED"]` in `config/config_overlapped.json`), sharing 100% of the 20 RTL files and identical `conv_accel` top-level ports.

---

## 1. Motivation & Bonus Specification

In the **Base** design (`docs/project.pdf` p. 8 & p. 27), `ready` remains `0` from job acceptance until the cycle after `done`. Consequently, while Job $k$ is finishing its last passes and flushing its output blocks through `output_streamer`, `input_loader` sits completely idle and cannot begin loading Job $k+1$.

The **Overlapped** design eliminates this inter-job load bubble by raising `ready` early — as soon as the input side has a free kernel bank and a free 2 KB image SRAM unit — while preserving every external contract:
- Every job keeps its own latched configuration `(K, M, s, bias, S, nb_m1, last_sz, base_unit, k_bank)`.
- Outputs leave strictly in job order; no pixel of Job $k+1$ begins computing until Job $k$'s `done` (`last_sent`) fires.
- Every job ends with its own 1-cycle `done` pulse.

---

## 2. Memory Partitioning for Zero-Conflict Preloading

No extra SRAM macros are added — the exact same **6 KB** (4 OpenRAM macros) support full inter-job overlap:

### 2.1 Dual-Bank `kernel_sram` (1 KB = 256 × 32)
- Maximum kernel size is $K = 16 \implies 256\text{ weights} = 64\text{ words}$.
- The 256-word `kernel_sram` comfortably holds **2 full 64-word banks** (with 128 words spare):
  - **Bank 0** (`k_bank = 0`): words `0..63` (`addr = {1'b0, 1'b0, word[5:0]}`)
  - **Bank 1** (`k_bank = 1`): words `64..127` (`addr = {1'b0, 1'b1, word[5:0]}`)
- Each new job flips `load_k_bank = ~pass_k_bank`, so `input_loader` writes Job $k+1$'s kernel into the inactive bank via Port 0 while `kernel_feeder` reads Job $k$'s kernel from the active bank via Port 1.

### 2.2 Dynamic Ping-Pong `image_sram` (4 KB = Unit 0 + Unit 1)
- Logical image row `r` ($0..63$) maps to physical 2 KB macro `phys_unit = base_unit ^ r[5]` in both `input_loader` (writes) and `image_reader` (reads).
- Two cases arise depending on the running job's image size $N$:
  1. **Running job has $N \le 32$ (`run_two_units = 0`)**: It occupies only `pass_base_unit`. The opposite macro `~pass_base_unit` is **immediately free** as soon as the running job finishes loading (`load_done`), so `next_base_unit = ~pass_base_unit` and Job $k+1$ starts preloading right away!
  2. **Running job has $N > 32$ (`run_two_units = 1`)**: It occupies `pass_base_unit` (rows `0..31`) and `~pass_base_unit` (rows `32..N-1`). Because tiles are issued top-to-bottom (`br = 0..nb-1`), once `br >= 4` ($R_0 \ge 32$) **and** `image_reader` finishes any in-flight pass that read rows `< 32` (`!(ir_busy && ir_reads_first)`), `pass_base_unit` is **permanently free** for the rest of Job $k$. Thus `next_base_unit = pass_base_unit`, and Job $k+1$ preloads its first 32 rows into `pass_base_unit` while Job $k$ finishes computing rows `32..N-1` on `~pass_base_unit`!

---

## 3. Hazard Prevention & `allow_second_unit` Backpressure

What if the **preloading** pending job ($k+1$) also has $N > 32$ and reaches row 32 while the running job ($k$) is still reading `~pend_base_unit`?

`controller.v` tracks exact physical unit ownership every cycle:
```verilog
wire run_needs_first  = run_valid &&
                        ((!issued_all && (br < 3'd4)) ||
                         (ir_busy && ir_reads_first) ||
                         (start_pass && (br < 3'd4)));
wire run_needs_second = run_valid && run_two_units &&
                        (!issued_all || ir_busy || start_pass);
wire run_uses_u0      = pass_base_unit ? run_needs_second : run_needs_first;
wire run_uses_u1      = pass_base_unit ? run_needs_first  : run_needs_second;
wire pend_second_free = (~pend_base_unit) ? !run_uses_u1 : !run_uses_u0;
assign allow_second_unit = load_for_run ? 1'b1 : pend_second_free;
```

- Inside `input_loader.v`: `stall_second = (state == ST_IMAGE) && cur_row[5] && !allow_second_unit`.
- If `stall_second` is `1`, `input_loader` cleanly deasserts `in_ready` and pauses right before writing row `32`, holding the AXI-style input stream with zero data loss.
- The exact cycle Job $k$ finishes its last `image_reader` access on `~pend_base_unit`, `allow_second_unit` rises and `input_loader` immediately resumes writing rows `32..N-1`!
- Verified by `tb_top_monitor.v` rules 5a/5b/5c: asserts **0** simultaneous reads and writes to the same `image_sram` unit or same `kernel_sram` bank across every cycle of every test.

---

## 4. Pending Job Slot & Zero-Cycle Promotion

`controller.v` adds a 1-deep pending job slot (`pend_valid`, `pend_K`, `pend_M`, `pend_shift`, `pend_bias`, `pend_size`, `pend_nb_m1`, `pend_last_sz`, `pend_base_unit`, `pend_two_units`, `pend_k_bank`, `pend_u0_ready`, `pend_u1_ready`, plus `load_for_run` and `ir_reads_first` — **~71 extra FFs** over Base):

1. **Early Accept (`accept_to_pend`)**: When `ready` rises while `run_state != RS_IDLE`, `cfg_*` latches into `pend_*`, `load_active <= 1`, `load_for_run <= 0`, and `input_loader` begins preloading into `(load_base_unit, load_k_bank)`.
2. **Concurrent Progress**: While Job $k$ runs/flushes, `first_unit_done` and `load_done` set `pend_u0_ready` and `pend_u1_ready`.
3. **Instant Promotion (`promote_pend = done && pend_valid`)**: On the exact rising edge of Job $k$'s `done` (`last_sent`), all `pend_*` registers transfer into the active compute registers (`job_K`, `job_M`, `job_bias`, `run_u0_ready`, `run_u1_ready`, etc.), `run_state` transitions immediately to `RS_RUN`, and if `input_loader` is still finishing Job $k+1$'s second unit, `load_for_run` flips to `1` seamlessly.
4. **Zero-Bubble Compute Start**: If `pend_u0_ready` is already `1` at promotion, Job $k+1$ issues its very first `start_pass` on the cycle immediately following Job $k$'s `done` — completely hiding the kernel + first-32-rows load latency!

---

## 5. Hardware Overhead & Verification Status

| Aspect | Base Build (`final/`) | Overlapped Build (`final_overlapped/`, `+define+OVERLAPPED`) | Delta |
| :--- | :--- | :--- | :--- |
| Flip-Flops (Yosys `stat.rpt`) | `5,465` FFs | `5,544` FFs (`+73` controller `pend_*` + `+6` loader/reader/feeder) | **`+79` FFs (`+1.45%`)** |
| Extra SRAM Macros | 0 (6 KB total) | 0 (reuses existing 6 KB via 2-bank kernel + unit ping-pong) | **0 KB** |
| PPA Area (stdcell + macros) | `1.4587 mm²` | `1.4657 mm²` | **`+0.0070 mm²` (`+0.48%`)** |
| Typical Clock / Power | `8.684 ns` / `11.67 mW` | `9.630 ns` / `77.87 mW` | `0/0/0/0/0/0/0 CLEAN` |
| Batch Total Cycles (`p4` / `p6` / `e08`) | `3,247` / `20,252` / `3,006` | **`3,011`** / **`19,674`** / **`2,216`** | **−7.3% / −2.9% / −26.3%** |
| Verification (`tb_top_monitor` / RTL / GLS) | 147/147 RTL + 147/147 GLS PASS (0 errors) | 147/147 RTL + 147/147 GLS PASS (0 errors) | Clean |
