# Stage 05 — Controller, Aggregation & Overlap (Flow & Architecture)

## 1. Role of `controller.v`

`controller.v` is the **master orchestrator** of `conv_accel`. Rather than a bloated 30-state FSM, it uses a clean **3-state compute FSM** (`RS_IDLE`, `RS_RUN`, `RS_FLUSH`) paired with decoupled hardware counters:
- **Issue-side tile cursor `(br, bc)`**: Decides *when* and *which* tile pass starts next.
- **Write-side tile cursor `(wbr, wbc, pv)`**: Tracks *which* tile is currently streaming out of `output_stage` into `output_sram` (allowing up to 2 passes in flight simultaneously!).
- **Loader readiness tracker (`run_u0_ready`, `run_u1_ready`)**: Enables Early Phase 3 ($N > 32$).
- **Ping-pong release tracker (`freed`)**: Ensures `output_sram` half `br % 2` is free before starting any pass of block row `br`.
- **Optional Overlapped Job Slot (`ifdef OVERLAPPED`)**: Tracks physical SRAM unit ownership and preloads the next job into `pend_*`.

---

## 2. The Four Concurrency Mechanisms Controlled Here

### 2.1 Option 1 — 2-Pass Overlap (`GAP_END = 10`, `GAP_SHORT = 14`)
```
Pass p:   [start_pass] ── compute ── [k_end0 @ E] ── drain PE(0,0) @ E+15 ── mux/scaler ── 16 writes (done @ E+34)
Pass p+1:                                         [start_pass' @ E+12] ── weight 0 reaches PE(0,0) @ E+16 (1 cyc after drain!)
```
- **Exact Spacing Rule**: `can_start` requires `since_end >= (short_next ? GAP_SHORT : GAP_END)`, `inflight != 2`, `!ir_pipe_busy`, `!kf_col0_busy`, and `half_free` (`br < freed + 2`).
- Because `start_pass` is registered (`start_pass <= can_start`), `since_end >= 10` gives `start' = E + 12`, placing Pass `p+1`'s first weight at `PE(r, c)` exactly **1 cycle after `PE(r, c)` drains**.

### 2.2 Early Phase 3 ($N > 32$)
- For each candidate tile `(br, bc)`, the highest image row it reads is:
  $$\text{tile\_max\_row} = 8\cdot \text{br} + \text{tile\_vrows} + K - 2$$
- If `tile_max_row < 32`, `data_ready = run_u0_ready` (goes `1` as soon as `first_unit_done` pulses after row 31!), so compute starts immediately while `input_loader` fills Unit 1 (`rows 32..N-1`).
- Once `tile_max_row >= 32`, `data_ready` smoothly switches to `run_u1_ready` (`load_done`).

### 2.3 Bottom-Row Tile Aggregation (`pass_agg_h`)
When the bottom block row (`br == nb_m1`) has height `last_sz <= 4`, full-width tiles (`bc < nb_m1`, all having width `sc = 8`) are grouped into a single pass across all 8 PE rows:

| `last_sz` (Bottom Height) | Max Tiles Packed (`agg_max`) | Active PE Rows Used (`pass_rows`) | Lane Mapping `map_lane(lane, agg_h)` |
| :---: | :---: | :---: | :--- |
| `1` | **8 tiles** | `cnt × 1` (up to 8) | `grp = lane`, `sub_row = 0` |
| `2` | **4 tiles** | `cnt × 2` (up to 8) | `grp = lane[2:1]`, `sub_row = lane[0]` |
| `3` | **2 tiles** | `cnt × 3` (up to 6) | `lane < 3 → (0, lane)`; `lane >= 3 → (1, lane - 3)` |
| `4` | **2 tiles** | `cnt × 4` (up to 8) | `grp = lane[2]`, `sub_row = lane[1:0]` |

- Notice the **corner tile** (`bc == nb_m1`, width `last_sz` which may be `< 8`) is left as its own normal pass (`pass_agg_h = 0`) so every aggregated tile has identical width `sc = 8` and identical stream length $L$!
- Because the **exact same `map_lane` function** runs in `image_reader` (for SRAM reads) and `controller` (for `output_sram` writes), pixels land in their exact row/word locations (`out_wr_row = {wbr[0], w_sub}`, `out_wr_word = {wbc + w_grp, pv[3]}`).

### 2.4 Base vs. Overlapped Mode (`ifdef OVERLAPPED`)
- **Base Mode (default)**:
  - `ready` is high **only** when `!nxt_load_active && (nxt_run_state == RS_IDLE)` — strictly obeying `docs/project.pdf` (after reset and after `done`).
  - `pend_*` slot is compiled out; `base_unit = 0`, `k_bank = 0`, `allow_second_unit = 1`.
- **Overlapped Bonus Mode (`+define+OVERLAPPED`)**:
  - `ready` rises early whenever `!nxt_load_active && !nxt_pend_valid && next_unit_free`.
  - Job $k+1$ preloads into the free image SRAM macro and alternate kernel bank (`~pass_k_bank`), pauses via `allow_second_unit` if it also needs the second macro, and promotes with **zero bubble** on Job $k$'s `done` (`promote_pend = done && pend_valid`).
