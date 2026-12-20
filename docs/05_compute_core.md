# conv_accel — Compute Core

| | |
| :--- | :--- |
| **Scope** | The 8×8 output-stationary array and its arithmetic: `systolic_array`, `pe`, `fast_arith` |
| **RTL files** | `rtl/systolic_array.v`, `rtl/pe.v`, `rtl/fast_arith.v`, `rtl/clk_gate.v` |
| **Builds** | Base and Overlapped (identical RTL) |
| **Source** | Submitted RTL (`rtl/`, Dec 2026) |
| **Related** | `04_feeding_computation.md` (inputs), `02_output_path.md` (consumer of the drained sums) |

---

## 1. Array Organisation

64 identical processing elements, 8 rows × 8 columns. `PE(r, c)` accumulates the output pixel `out[R0 + r][C0 + c]` for the whole `K × K` window.

| Link | Width | Direction | Carries |
| :--- | :---: | :--- | :--- |
| `x_in → x_out` | 8 b | left → right, 1 PE per cycle | Image pixels |
| `bus_in → bus_out` | 24 b | top → bottom, 1 PE per cycle | Kernel packets **and** drained 24-bit sums |

Only edge PEs touch the outside world; every multiply-accumulate happens inside the array and every PE talks only to its direct neighbours. The right-hand `x_out` of column 7 is not connected, so synthesis removes those registers (64 × 60 − 8 × 8 = 3,776 flip-flops in the array).

```
        w_in[c0]   w_in[c1]  ...  w_in[c7]      (24-bit, skewed 2 cycles per column)
           │          │              │
x_in[r0] ─▶ PE(0,0) ─▶ PE(0,1) ─ ... ─▶ PE(0,7)
x_in[r1] ─▶ PE(1,0) ─▶ PE(1,1) ─ ... ─▶ PE(1,7)
   ⋮           │          │              │
x_in[r7] ─▶ PE(7,0) ─▶ PE(7,1) ─ ... ─▶ PE(7,7)
           ▼          ▼              ▼
       bus_out[0] bus_out[1] ...  bus_out[7]   ──▶ output_stage
```

**Why output-stationary.** At `K = 16` each output needs 256 MACs. Keeping the sum inside the PE means no partial sums are written to or read from SRAM, and no multi-pass accumulation logic is needed outside the array.

---

## 2. Processing Element (`pe`)

### 2.1 Interface and state

| Item | Detail |
| :--- | :--- |
| Inputs | `x_in` (8 b), `bus_in` (24 b), `pipe_en`, `reg_clk_in` (shared row clock when `EXT_REG_CLK = 1`) |
| Outputs | `x_out` (8 b), `bus_out` (24 b), both registered |
| Registers | `acc` (24 b), `director` (4 b), `x_out`, `bus_out`: 60 flip-flops per PE |

### 2.2 Bus decode

A packet is a kernel packet when `bus_in[23:16] == 8'hFF`. The maximum legal sum is `16² × 255² = 16,646,400 = 0xFE0100`, so the top byte of a real sum is at most `0xFE` and can never be confused with a packet.

| Signal | Source |
| :--- | :--- |
| `k_valid` | tag `8'hFF` and `bus_in[15]` |
| `k_end` | tag `8'hFF` and `bus_in[14]` |
| `k_dir_init` | `bus_in[13:10]` |
| `k_weight` | `bus_in[7:0]` |

### 2.3 Behaviour per cycle

| Condition | `acc` | `director` | `bus_out` |
| :--- | :--- | :--- | :--- |
| `k_valid` (weight packet) | `acc + x_in × k_weight` (fused MAC) | unchanged | passes `bus_in` down |
| `k_valid && k_end`, director idle | final MAC as above | loaded with `k_dir_init` | `bus_in` with `dir_init + 1` |
| `director` counting (not 15) | held | `+1` | passes `bus_in` down (sums from PEs above); an end packet still leaves with `dir_init + 1` |
| `director == 15` (`drain_now`) | cleared to 0 | returns to 0 | `acc` (this PE's finished sum) |
| otherwise | held | idle | passes `bus_in` down |

`x_out` always follows `x_in` one cycle later. The end packet is ignored for loading while the director is still counting, which is what lets a new pass's packets flow through a PE that is still draining.

### 2.4 Self-timed drain

No global drain control exists. The end packet of column `c` enters at cycle `E + 2c`. `PE(r, c)` sees `dir_init = seed(c) + r` (each hop adds 1), loads it into `director`, counts up to 15 and then drives its sum onto `bus_out`. Sums from higher rows pass through lower PEs untouched.

Exit cycle of `PE(r, c)`'s sum at the bottom edge (row 7):

`t_exit(r, c) = (E + 2c + r) + (15 − seed(c) − r) + 1 + (7 − r) = E + 23 + (2c − seed(c)) − r`

With `seed = {1, 3, 5, 7, 1, 3, 5, 7}`:

| Columns | `2c − seed(c)` | Exit of row 7 … row 0 |
| :---: | :---: | :--- |
| 0..3 | −1 (all four) | `E + 15 … E + 22`, all four columns in lockstep |
| 4..7 | +7 (all four) | `E + 23 … E + 30`, exactly 8 cycles later, no gap, no collision |

The seed values are what make four columns arrive together; `mux_director` and the 4 scaler lanes in the output path rely on this.

---

## 3. Arithmetic (`fast_arith.v`)

### 3.1 Module list

| Module | Function | Used by |
| :--- | :--- | :--- |
| `csa` (W-bit) | 3:2 carry-save adder: `s = a ^ b ^ c`, `carry = maj(a, b, c)` | all trees |
| `brent_kung_24` | 24-bit Brent-Kung prefix adder (cin = 0) | `dadda_mac_8x8_24` |
| `kogge_stone_32` | 32-bit prefix adder with carry-out. **Despite its name it is a Brent-Kung adder** (kept for compatibility with testbenches) | `dadda_mul_24x8`, `scaler` bias adder |
| `kogge_stone_24` | 24-bit Kogge-Stone adder, kept for standalone use only | not instantiated in the datapath |
| `dadda_mac_8x8_24` | `res = acc + a × b` (mod 2²⁴) | `pe` |
| `dadda_mul_24x8` | `prod = a × b` (24 × 8 → 32 bit) | `scaler` |

### 3.2 Fused MAC (`dadda_mac_8x8_24`)

The 8 partial products and `acc` form 9 rows, reduced by four 3:2 stages and one carry-propagate adder:

| Stage | Rows | Operation |
| :---: | :--- | :--- |
| 1 | 9 → 6 | 3 CSAs: `(p0,p1,p2)`, `(p3,p4,p5)`, `(p6,p7,acc)` |
| 2 | 6 → 4 | 2 CSAs |
| 3 | 4 → 3 | 1 CSA |
| 4 | 3 → 2 | 1 CSA |
| CPA | 2 → 1 | one `brent_kung_24` |

A plain `acc <= acc + x * w` would synthesise a multiplier carry-propagate adder followed by a separate 24-bit accumulator adder in series. The fused tree has a single carry-propagate stage and needs **no extra pipeline flip-flops** (pipelining the PE would add 1,024 flip-flops across 64 PEs).

### 3.3 Scaler multiplier (`dadda_mul_24x8`)

8 partial products reduced 8 → 6 → 4 → 3 → 2 by four CSA stages, then the 32-bit prefix adder.

### 3.4 Prefix adder choice

Brent-Kung needs far fewer prefix operators than Kogge-Stone (design notes quote 55 against 170 for the 24-bit adder, about 3× fewer, across 64 PEs) at the cost of more logic levels, which the tree structure and the single-stage MAC path can afford at the target clock.

---

## 4. Clock Gating and Power

| Gate | Count | Drives | Enable |
| :--- | :---: | :--- | :--- |
| `u_row_cg` (in `systolic_array`) | 8 (one per row) | `x_out`, `bus_out`, `director` of the whole row (`EXT_REG_CLK = 1`) | `pipe_en` |
| `u_acc_cg` (in each `pe`) | 64 | 24-bit `acc` | `pipe_en && (k_valid || drain_now)` |

- Sharing one gate per row replaced 64 per-PE gates that had the same enable, collapsing 64 clock-tree roots into 8.
- The accumulator clock is off during kernel gaps, drain waits and idle tiles.
- Operand isolation was removed: the accumulator is already clock-gated, so the extra AND gates (more than 2,500 across the array) only added logic and delay.
- `pipe_en` comes from the top-level `array_drain_cnt`, which keeps the array alive for the stream plus the drain and then lets everything gate off.

---

## 5. Verification

| Check | Result |
| :--- | :--- |
| `tb_pe` | PASS |
| `tb_systolic_array` | PASS |
| `tb_input_to_array` | PASS (feeders + array) |
| Arithmetic modules (`dadda_mac_8x8_24`, `dadda_mul_24x8`, `brent_kung_24`, `kogge_stone_32`) | Checked against behavioural `*` and `+` over all 65,536 `(a, b)` pairs × 4 operand patterns: 0 mismatches (design notes) |
| Full chip | 147/147 RTL and GLS, including maximum accumulation (`0xFE0100`) in `e04_n64_k16_max` and `e02_s1_s31` |

---

## 6. Notes on Stale Source Comments

- The header of `pe.v` and `fast_arith.v` mentions a Kogge-Stone final adder in the MAC. The actual instantiation is `brent_kung_24`.
- The header of `pe.v` also lists operand isolation (`mul_x`, `mul_w`, `mac_acc` forced to zero when `k_valid` is low). That logic was removed; the accumulator is clock-gated by `u_acc_cg` instead (see the comment above `dadda_mac_8x8_24` in the same file).
- The `kogge_stone_32` module in `fast_arith.v` implements a Brent-Kung adder (name kept for testbench compatibility); its own header comment says so.
- `output_streamer.v` header mentions a 4-entry FIFO; the code implements 5 entries.