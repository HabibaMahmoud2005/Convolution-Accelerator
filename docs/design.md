# Convolution Accelerator: Design Document

<!-- Team ID: Txx | Members (name, ID): ... | Course: CMPG307, Fall 2026 -->

## 1. Architecture

### 1.1 Overview and block diagram
<!-- Top-level blocks and how they connect. -->

### 1.2 Dataflow
<!-- Chosen dataflow and why. Numbers behind the decision. -->

### 1.3 Mapping of the convolution onto the 8×8 array
<!-- Which PE computes what, in which order. Skew and timing. -->

### 1.4 Tiling
<!-- Tile size, tile order, halo, edge tiles. Numbers: tiles per job, cycles per tile. -->

### 1.5 Large kernels
<!-- How K up to 16 is handled. Numbers: steps per tile, accumulator width. -->

### 1.6 Memory
<!-- Image storage, kernel storage, result buffer. Why SRAM, why this layout. -->
<!-- Numbers: bytes per buffer, banks, ports used. -->

### 1.7 Controller
<!-- FSM states, counters, valid-bit data movement, stall handling. -->

### 1.8 Input and output sides
<!-- Handshake, unpacking and repacking, back pressure. -->

### 1.9 Output stage
<!-- Rescale rule implementation, bit widths, rounding. -->

## 2. Flip-Flop Count per Block
<!-- Taken from the synthesis report. -->

| Block | Flip-flops | What it stores |
|---|---|---|
|  |  |  |
| **Total** |  |  |

## 3. Macros Used

| Macro | Count | Capacity each | Role |
|---|---|---|---|
|  |  |  |  |
| **Total capacity** |  |  |  |

## 4. Waived Flow Checks
<!-- One entry per waived check. If none were waived, say so. -->

| Check | Reason | Evidence |
|---|---|---|
|  |  |  |

## 5. `.lib` Side Effect
<!-- max_transition fix, timing tables stop at 0.04 ns, slews are extrapolated. -->

## 6. PPA of the Submitted Run
<!-- All values read from final/metrics.json. -->

| Metric | Value |
|---|---|
| CLOCK_PERIOD |  |
| Worst setup slack (nom_tt_025C_1v80) |  |
| Effective clock period |  |
| Cycles, N=64 K=3 |  |
| Cycles, N=64 K=16 |  |
| Total cycles |  |
| Time |  |
| Stdcell area |  |
| Macro area |  |
| Total area |  |
| Power (power__total) |  |
| Energy |  |

## 7. Team Contributions

| Member | ID | Contribution |
|---|---|---|
|  |  |  |

## 8. Bonus: Overlapped Jobs (only if attempted)

### 8.1 Design changes
<!-- Second config registers, earlier ready, control changes. -->

### 8.2 Base vs. overlapped

| Metric | Base | Overlapped |
|---|---|---|
| Area |  |  |
| Power |  |  |
| Batch total cycles |  |  |