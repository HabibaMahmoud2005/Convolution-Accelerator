# Stage 03 — Systolic Core & Arithmetic (Flow & Architecture)

## 1. The 8×8 Output-Stationary Systolic Array

The compute core consists of **64 identical Processing Elements (`pe.v`)** arranged in 8 rows (`r = 0..7`) × 8 columns (`c = 0..7`):
- **Horizontal links (`x_in → x_out`, 8-bit)**: Carry image pixels left-to-right, 1 PE per clock cycle.
- **Vertical links (`bus_in → bus_out`, 24-bit)**: Carry **both** downward-flowing kernel packets AND downward-draining 24-bit output sums, 1 PE per clock cycle.
- **Strict neighbor-only compliance**: Only edge PEs connect to the feeders / output stage; every convolution MAC happens inside the array.

```
          w_in[col 0]    w_in[col 1]   ...   w_in[col 7]   (24-bit vertical bus, 2c skew)
               │              │                   │
               ▼              ▼                   ▼
x_in[row 0] ─▶[PE 0,0]──────▶[PE 0,1]─── ... ───▶[PE 0,7]
               │              │                   │
x_in[row 1] ─▶[PE 1,0]──────▶[PE 1,1]─── ... ───▶[PE 1,7]
               ⋮              ⋮                   ⋮
x_in[row 7] ─▶[PE 7,0]──────▶[PE 7,1]─── ... ───▶[PE 7,7]
               │              │                   │
               ▼              ▼                   ▼
          bus_out[0]     bus_out[1]    ...   bus_out[7]    (to output_stage)
```

---

## 2. In-Band 24-Bit Vertical Bus & 4-Bit Self-Timed Director

How do 64 PEs know *when* to stop accumulating and *when* to inject their finished 24-bit sum onto the shared vertical bus without colliding with weights or with sums from PEs above them?

### 2.1 Unambiguous Packet Tag (`8'hFF`)
- Max possible accumulator value: $K_{\max}^2 \times 255^2 = 256 \times 65{,}025 = 16{,}646{,}400 = \text{0xFE0100}$.
- Therefore, for **every** legal convolution sum, bits `[23:16]` are in `0x00..0xFE` — **never `0xFF`**!
- Kernel packets place `8'hFF` in `[23:16]`:
  `[23:16] = 8'hFF | [15] = valid | [14] = end | [13:10] = dir_init | [9:8] = 2'b00 | [7:0] = weight`.
- Idle cycles carry `24'hFF0000` (`valid = 0`).

### 2.2 Why `GATE_SEED = {1, 3, 5, 7, 1, 3, 5, 7}` Aligns All 8 Columns Perfectly
Trace what happens when the **end packet** (`valid = 1, end = 1`) enters column `c` at cycle $E + 2c$:
1. Each PE in column `c` increments `dir_init` by `+1` as it forwards the end packet downward.
2. So `PE(r, c)` sees `dir_init = seed(c) + r` at cycle $E + 2c + r$, performs its final MAC, and loads `director <= seed(c) + r`.
3. `director` counts up by `+1` each cycle until `4'b1111` (`15`), which takes $15 - (\text{seed}(c) + r)$ cycles.
4. On the `director == 15` cycle (`drain_now`), `PE(r, c)` drives `bus_out <= acc`, clears `acc <= 0`, and returns `director <= 0`.
5. Its sum then takes $7 - r$ additional hops to exit row 7 (`bus_out[c]`).

Compute the exact exit cycle of `PE(r, c)` at row 7:
$$t_{\text{exit}}(r, c) = \underbrace{(E + 2c + r)}_{\text{end arrives}} + \underbrace{(15 - \text{seed}(c) - r)}_{\text{wait to drain}} + \underbrace{1}_{\text{drain reg}} + \underbrace{(7 - r)}_{\text{hops to row 7}} = E + 23 + (2c - \text{seed}(c)) - r$$

Look at the magic of $2c - \text{seed}(c)$:
- **Columns `0, 1, 2, 3`** (`seed = 1, 3, 5, 7`): $2c - \text{seed}(c) = \mathbf{-1}$ for **all four columns**!
  - Row `7` exits at $E + 15$, row `6` at $E + 16$, ..., row `0` at $E + 22$ — **all 4 columns in lockstep, 8 consecutive cycles!**
- **Columns `4, 5, 6, 7`** (`seed = 1, 3, 5, 7`): $2c - \text{seed}(c) = \mathbf{+7}$ for **all four columns**!
  - Row `7` exits at $E + 23$, row `6` at $E + 24$, ..., row `0` at $E + 30$ — **exactly 8 cycles later, zero gaps, zero collisions!**

---

## 3. Custom Fused Carry-Save MAC & Depth-1 Clock Gating

### 3.1 Fused Dadda CSA + Kogge-Stone MAC (`dadda_mac_8x8_24`)
Standard Verilog `acc <= acc + x * w` synthesizes two serial carry-propagate stages (a multiplier CPA followed by a 24-bit accumulator CPA). Instead, `fast_arith.v` fuses all **8 partial products + `acc`** into a single **9-row, 4-stage 3:2 Carry-Save Adder (CSA) tree**:
- Stage 1: `9 → 6` rows (3× 24-bit CSA)
- Stage 2: `6 → 4` rows (2× 24-bit CSA)
- Stage 3: `4 → 3` rows (1× 24-bit CSA)
- Stage 4: `3 → 2` rows (1× 24-bit CSA)
- Final addition: **one** 24-bit 5-level **Kogge-Stone parallel-prefix adder** (`kogge_stone_24`).
- **Benefit**: Cuts MAC critical path dramatically with **zero extra pipeline flip-flops** (avoiding +1,024 FFs across 64 PEs).

### 3.2 Operand Isolation & Depth-1 ICG Clock Gating
- Whenever `k_valid == 0` (idle array, kernel gaps `L - K`, drain waits, or inactive tile rows/columns), `mul_x`, `mul_w`, and `mac_acc` are forced to `0` so the entire CSA+KS24 tree stops toggling.
- Two **parallel (depth-1, non-nested)** `sky130_fd_sc_hd__dlclkp_4` ICG cells gate every PE's clocks:
  - `u_reg_cg` (`pipe_en`): turns off 36 FFs (`x_out`, `bus_out`, `director`) whenever no pass is in flight (`inflight == 0`).
  - `u_acc_cg` (`pipe_en && (k_valid || drain_now)`): turns off the 24-bit `acc` register during every single gap cycle, drain wait, and idle tile!
