# Optimization Plan — Simple & Clear Guide

---

## Where We Are Today (Baseline)

Right now, across all 6 public tests (`p1` to `p6`, 9 jobs total):

| Metric | Current Value | What It Means |
| :--- | :--- | :--- |
| **Total Cycles** | **35,134 cycles** | Total clock ticks to finish all 6 tests |
| **Clock Period** | **24.0 ns** (41.7 MHz) | Time of 1 clock tick |
| **Total Real Time** | **843 µs** | `35,134 × 24 ns` — **this is what we want to shrink!** |
| **Power** | **30.8 mW** | Mostly Flip-Flops (32%), SRAMs (29%), and Clock (27%) |

> **Goal**: Total Time = **Cycles × Clock Period**.
> If we cut **Cycles** by ~23% AND cut **Clock Period** by ~35%, our chip runs **~2× faster** (half the time and half the energy!).

---

## Part 1 — Save Cycles (Do More Work in Parallel)

These ideas reduce how many clock cycles a job takes.

| # | Optimization | What It Does (Plain English) | Avg Cycles Saved | Example | Hardware Added | Power | Verdict |
| :-: | :--- | :--- | :---: | :--- | :---: | :---: | :---: |
| **1** | **Overlapped Pass Start** (`director = 10011`) | Start feeding the **next pass** while the **old pass** is still draining out of the array (saves 15 cycles every pass). | **~7.4%** *(~2,520 cyc)* | `p1`: 319 → 274<br>`p6`: saves 1,665 cyc | 🟢 Low–Med | Same (less energy) | **✅ Do First** |
| **2** | **Start Computing After Unit 0 Is Full** *(Early Phase 3)* | For large images (`N > 32`), start computing on **Unit 0** right away while **Unit 1** loads in parallel. | **~3.2%** avg *(up to **10%** on `N=64`)* | `p6`: saves 1,024 cyc (512 per job) | 🟢 Low | Same (less energy) | **✅ Do First** |
| **3** | **Remove Wasted FSM Bubbles** | Remove the 4 idle cycles our controller currently wastes between every pass. | **~2.0%** *(~700 cyc)* | `p1`: saves 20 cyc<br>`p6`: saves 460 cyc | 🟢 Low | Lower | **✅ Do First** |
| **4** | **Row Aggregation** *(Bottom Flat Rows Only)* | Pack thin bottom output rows (height 1–4) into **one pass** instead of running almost-empty passes. | **~8.5%** *(~2,909 cyc)* | `p2`: saves 74 cyc<br>`p6 (K=16)`: saves 2,050 cyc! | 🟡 Medium | Lower energy | **⭐ Do Next** |
| **5** | **Multi-Job Overlap** *(4-Quarter Kernel + Unit 0 Reuse)* | While Job 1 finishes on Unit 1, preload Job 2's kernel into the next quarter and Job 2's image into the free Unit 0 (free after 4 block rows). | **~2.9%** avg *(**7–10%** on multi-job)* | `p4 (3 jobs)`: saves 298 cyc<br>`p6 (2 jobs)`: saves 699 cyc | 🟡 Medium | Slight ↑ peak, ↓ energy | **⭐ Do Next** |
| **6** | **Skip Empty Columns on Narrow Tiles** | When a right-edge tile only uses columns 1–4, don't waste 8 cycles draining empty columns 5–8. | **~0.5%** *(~168 cyc)* | `p2`: saves 24 cyc<br>`p6`: saves 56 cyc | 🟢 Low | Lower | **⭐ Do Next** |
| **7** | **Column Aggregation** | Pack thin right-edge vertical strips into vertical passes. | **+6.4%** extra *(~2,195 cyc)* | `p6`: saves ~1,731 extra cyc | 🔴 High | Higher | **❌ Skip for Now** *(too complex)* |
| **8** | **Row Scan Mode** | Scan the whole image line-by-line instead of 8×8 blocks. | **+0.2%** over #4 *(only 61 cyc!)* | Breaks double-buffered output SRAM | 🔴 High | Higher | **❌ Skip** *(not worth it)* |

---

## Part 2 — Make the Clock Faster (Shrink 24 ns → ~15–16 ns)

Every clock cycle currently takes **24 ns** because of a few slow paths. Here they are in exact order from slowest to fastest (from our real chip report):

1. **Slowest (#1) — Scaler (`23.1 ns`)**: Computing `1 << (shift - 1)` + `acc × M` + add all in 1 cycle.
2. **#2 — Input Loader (`22.7 ns`)**: Subtracting `N - col` and muxing carry bytes in 1 cycle.
3. **#3 — Kernel Gate (`19.2 ns`)**: Sending `active` across all 8 columns.
4. **#4 — PE Multiply + Add (`18.2 ns`)**: Doing `x × w` and `+ acc` in 1 cycle.
5. **#5 — SRAM Limit (`15.7 ns`)**: The OpenRAM memory itself cannot go much faster than ~15–16 ns.

> **Important Insight**: You must fix **Scaler** and **Input Loader** *first*. Pipelining the PE alone won't speed up the clock until those two are fixed!

| # | Optimization | What It Does (Plain English) | Clock Speedup | Time Saved | Hardware Added | Power | Stage & Verdict |
| :-: | :--- | :--- | :---: | :---: | :---: | :---: | :---: |
| **9** | **Fix Scaler** *(Pre-compute rounding + split mult/add)* | Compute the rounding number once when the job starts, and split multiply & add into 2 short stages. | `24 → 20.5 ns` | **~15% faster** on ALL jobs | 🟢 Low *(~140 FFs)* | Lower | **✅ Stage 2 — Do First** |
| **10** | **Simplify Input Loader** | Keep a simple countdown register for "bytes left in row" instead of subtracting `N - col` every cycle. | `20.5 → 19.5 ns` | **~19% faster** *(with #9)* | 🟢 Low | Lower | **✅ Stage 2 — Do First** |
| **11** | **PE Pipelining** *(Split `x × w` and `+ acc`)* | Put a register between the multiplier and accumulator inside each PE so each stage is tiny and fast. | `18.2 → 16.0 ns` *(hits SRAM limit!)* | **~33% faster** *(with #9, #10)* | 🟡 Med–High *(+1,024 FFs)* | +10% mW, but **−25% Energy** | **⭐ Stage 2/3 — Compare vs #12** |
| **12** | **Fast Adder/Multiplier Tree** *(Half/Full Adders + Carry-Save)* | Replace Verilog `*` with a custom fast Wallace/Dadda tree of half & full adders inside PE & Scaler. | Similar to #11, **without** the 1,024 extra FFs! | **~25–33% faster** | 🟢 Low–Med | **Lower** mW & Energy | **⭐ Stage 3 — Best Code Opt** |

---

## Part 3 — Save Power & Shrink Area

| # | Optimization | What It Does (Plain English) | Expected Benefit | Hardware Added | Stage & Verdict |
| :-: | :--- | :--- | :--- | :---: | :---: |
| **13** | **Turn Off Idle SRAM Ports** (`csb` gating) | Make sure unused SRAMs (like Unit 1 when `N ≤ 32`) stay disabled when not reading/writing. | Cuts up to **29% SRAM power** | 🟢 Low | **✅ Stage 2 — Do First** |
| **14** | **Mute Idle PE Multipliers** *(Operand Isolation)* | Force multiplier inputs to `0` during kernel gaps so gates stop toggling uselessly. | Cuts **20–40% logic power** | 🟢 Low | **⭐ Stage 2 — Easy Win** |
| **15** | **Clock Gating Idle PEs** | Stop clocking PE rows/columns that aren't used (e.g., during loading or narrow tiles). | Directly cuts **58% FF+Clock power** | 🟢 Low | **⭐ Stage 3** |
| **16** | **Tune LibreLane Config & Floorplan** | Move SRAMs closer to feeders, shrink die size (`2.4 → ~2.0 mm²`), clean up extra buffers. | Smaller chip + extra **~1 ns** faster | 🟢 None *(config only)* | **⭐ Stage 4** |

---

## The Big Picture — Expected Results Step by Step

| Stage | What We Add | Total Cycles (`p1..p6`) | Clock Period | Total Time | Speedup |
| :--- | :--- | ---: | :---: | ---: | :---: |
| **Now (Baseline)** | Current chip | 35,134 | 24.0 ns | **843 µs** | **1.0×** |
| **Stage 2 (Easy + Medium Wins)** | Overlap `10011` + Early Phase 3 + Zero-Bubble + Row Agg + Multi-Job + Scaler/Loader fix | ~26,950 *(−23%)* | ~19.0 ns | **~512 µs** | **1.65×** |
| **Stage 3 (Code Optimization)** | Custom Half/Full Adder Multiplier (or PE Pipeline) + Clock Gating | ~27,000 *(−23%)* | ~16.0 ns | **~432 µs** | **1.95×** |
| **Stage 4 (Config Tuning)** | Floorplan + LibreLane config tuning | ~27,000 *(−23%)* | ~15.0 ns | **~405 µs** | **2.08×** |

---

## Simple Checklist: What to Do First vs. Later

- **✅ Do First (Stage 2 — High gain, Low risk)**:
  1. Overlapped Pass Start (`director = 10011`)
  2. Early Phase 3 (compute on Unit 0 while Unit 1 loads)
  3. Remove the 4-cycle FSM bubble between passes
  4. Fix Scaler + Input Loader timing (instant `24 → ~19.5 ns` clock!)
  5. Turn off idle SRAM ports (`csb`) + mute idle PE multipliers
- **⭐ Do Next (Stage 2b — Medium effort, Big gain)**:
  6. Row Aggregation (flat bottom rows)
  7. Multi-Job Overlap (4-quarter kernel + reuse Unit 0 after 4 block rows)
  8. Skip empty columns 5–8 on narrow tiles
- **🔧 Stage 3 (AI Code Optimization)**:
  9. Custom Half/Full Adder multiplier tree + Carry-Save MAC (or PE pipelining) + Clock gating
- **🎛 Stage 4 (Config Tuning)**:
  10. Floorplan & LibreLane `config.json` tuning
- **❌ Skip**:
  - Column Aggregation *(too complex for the extra gain)*
  - Row Scan *(breaks double-buffered output memory)*
