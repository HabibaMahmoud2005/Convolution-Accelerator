# Stage 02 — Input Subsystem (Flow & Architecture)

## 1. Mission of the Input Subsystem

The input stream delivers **continuous, tightly packed 32-bit words** (4 pixels/word, no padding between image rows), whereas the 8×8 systolic array needs **8 parallel pixel streams skewed by 1 cycle/row** and **8 parallel weight streams skewed by 2 cycles/column**.

The input subsystem bridges these two worlds in three steps:
1. **Unpack & Row-Align (`input_loader`)**: Stores the kernel densely in `kernel_sram` (1 KB) and unpacks the image across row boundaries into **word-aligned rows** inside `image_sram` (4 KB).
2. **Conflict-Free Image Streaming (`image_reader` + `row_feeder`)**: Reads up to 2 image words/cycle without any arbiter and shifts pixels into the 8 left-edge array lanes (`x_in`).
3. **Timed Kernel Streaming (`kernel_feeder` + `8× kernel_gate`)**: Prefetches kernel words, inserts row-end idle gaps (`L - K`), attaches `8'hFF` packet headers + drain seeds, and skews columns `1..7` by `2*c` cycles (`w_in`).

---

## 2. Why Word-Aligned Image Storage Eliminates All Port Conflicts

### Memory Layout in `image_sram` (2 × 2 KB = 4 KB)
- Each image row has at most $N = 64$ pixels = **16 words**.
- **Unit 0** (`u_sram0`, `512 × 32`) holds 32 rows (`0..31` in Base; `base_unit ^ r[5]` in Overlapped).
- **Unit 1** (`u_sram1`, `512 × 32`) holds 32 rows (`32..63`).
- Address of row `r`, word `w` is simply `{r[4:0], w[3:0]}` — **zero multipliers or adders needed to compute addresses!**
- Because `input_loader` uses a 3-byte `carry_buf` to re-align rows that do not start on a multiple of 4 ($N \bmod 4 \ne 0$), every row in SRAM starts cleanly at byte 0 of word 0 (inserting at most 1 flush cycle when leftover carry bytes complete a row).

### The Zero-Arbiter Dual-Port Proof (`image_reader`)
For a tile with width `sc` and kernel size `K`:
- Each input row needs $L_r = \text{sc} + K - 1$ pixels.
- `image_reader` pads the stream length to a multiple of 4: $L = \lceil L_r / 4 \rceil \cdot 4$.
- Every tile starts at column $C_0 = 8 \cdot \text{bc}$ (always a multiple of 4!).
- Lane $r$ runs identically to lane 0, delayed by $r$ cycles. Lane $r$ requests a new 32-bit word only when $(t - r) \bmod 4 = 0$.
- Therefore, in **any** clock cycle $t$:
  - Among lanes `{0, 1, 2, 3}` (which have distinct residues mod 4), **at most ONE lane** needs a word → served exclusively by **Port A (`rd0`/`ld0`)**.
  - Among lanes `{4, 5, 6, 7}` (also distinct residues mod 4), **at most ONE lane** needs a word → served exclusively by **Port B (`rd1`/`ld1`)**.
- **Result**: Zero arbitration, zero stalls, 100% deterministic timing!

---

## 3. Worked Cycle-Exact Alignment Example (`start_pass` at Cycle $s$)

Suppose `start_pass = 1` at cycle $s = 10$, with $K = 3$, $\text{sc} = 8$:
- $L_r = 8 + 3 - 1 = 10 \implies L = \lceil 10/4 \rceil \cdot 4 = 12$, `pass_gap` $= L - K = 9$.

| Cycle | `image_reader` + `row_feeder` (Lane 0) | `kernel_feeder` + `kernel_gate` (Col 0) |
| :---: | :--- | :--- |
| $s = 10$ | `start_pass = 1`; latches `R0, C0, sr, sc, K, Lr, L` | `start_pass = 1`; latches `K, gap=9, cols`; registers `k_rd_en=1, addr=0` |
| $s+1 = 11$ | `run = 1, i=0, q=0`; `rdw0 = 1`; registers `rd0_en = 1` | `kernel_sram` reads word 0; `k_rd_pending <= 1` |
| $s+2 = 12$ | `image_sram` reads row `R0` word `C0/4`; registers `ld0_en = 1` | `k_rd_data` arrives → loads `kreg0`, sets `start_col0_reg <= 1` |
| $s+3 = 13$ | `row_feeder` loads 4 pixels into `lane_reg[0]` (`ld0_en = 1`) | `kernel_gate[0]` sees `start_col = 1` → activates for cycle $s+4$ |
| **$s+4 = 14$** | **`x_in[0]` = pixel 0 enters `PE(0,0)`** | **`w_in[0]` = weight 0 enters `PE(0,0)`!** |

Now check **`PE(r, c)`** for weight $n$ (row $i$, col $j$ of kernel):
- Weight $n$ enters col $c$ at $s + 4 + n + 2c$ (due to the 2-cycle/column skew chain) and travels $r$ hops down → arrives at `PE(r, c)` at **$s + 4 + n + r + 2c$**.
- Pixel $n + c$ (shifted $c$ columns right in the same input row) enters row $r$ at $s + 4 + (n + c) + r$ and travels $c$ hops right → arrives at `PE(r, c)` at **$s + 4 + n + r + 2c$**.
- **Exact match at all 64 PEs for every $K \in [2, 16]$!**

---

## 4. Bottom-Row Aggregation in `image_reader`
When `cfg_agg_h` $\in \{1, 2, 3, 4\}$ (bottom block row with height $\le 4$), `map_lane(lane, cfg_agg_h)` splits the 8 PE rows into horizontal groups `grp` of height `agg_h` (`sub_row = 0..agg_h-1`):
- `row = R0 + sub_row + i`
- `word = C0/4 + 2*grp + q/4` (since each full 8-column tile shifts by 8 pixels = 2 words!).
- Because `2*grp` is an integer word offset, **word alignment and the zero-arbiter Port A/B invariant remain 100% preserved!**
