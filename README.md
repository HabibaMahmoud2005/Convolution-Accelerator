<div align="center">

<img src="./assets/banner.svg" width="100%" alt="Convolution Accelerator (conv_accel)"/>

<br/>

<img src="./assets/badges.svg" width="90%" alt="Verilog-2005 · SkyWater SKY130A · LibreLane 3.0.14 · 0 DRC/LVS/Antenna · 147/147 GLS PASS"/>

<br/><br/>

<a href="https://habibamahmoud2005.github.io/Convolution-Accelerator/">
<img src="./assets/launch-sim-btn.svg" width="340" alt="Launch Live Interactive Simulator"/>
</a>

</div>

<br/>

A streaming 2D convolution accelerator for unsigned 8-bit images, built around an **8×8 output-stationary systolic array**. Designed for **CMPG307 — VLSI Design (Fall 2026)**, Computer Engineering Department, Cairo University, and taken from RTL to a signed-off GDSII layout on **sky130A** with **LibreLane**.

<div align="center">
<img src="./assets/systolic-array-sim.svg" width="100%" alt="8x8 Output-Stationary Systolic Array Dataflow"/>
</div>

---

## Table of Contents

- [Overview](#overview)
  - [Highlights](#highlights)
- [Results at a Glance](#results-at-a-glance)
- [Architecture](#architecture)
  - [Dataflow](#dataflow)
  - [Pipeline stages](#pipeline-stages)
- [Key Design Decisions](#key-design-decisions)
- [Interactive Simulator](#interactive-simulator)
- [Base and Overlapped Builds](#base-and-overlapped-builds)
- [Project Structure](#project-structure)
- [Getting Started](#getting-started)
- [Interface](#interface)
- [Verification](#verification)
- [Physical Implementation](#physical-implementation)
- [Documentation](#documentation)
- [Team](#team)

---

## Overview

`conv_accel` computes a stride-1, no-padding convolution of an `N × N` image (`N` = 16..64) with an unflipped `K × K` kernel (`K` = 2..16) and produces an `S × S` output (`S = N − K + 1`, 1..63):

```text
y[r][c] = min( ⌊ (acc[r][c] · M + 2^(s−1)) / 2^s ⌋ , 255 )
acc[r][c] = Σ(i=0..K−1) Σ(j=0..K−1) I[r+i][c+j] · W[i][j]
```

- `M` (1..255) is an integer scale, `s` (0..31) a right shift. Exact halves round up; for `s = 0` no bias is added.
- Input and output are 32-bit streams with valid/ready handshakes, 4 pixels per word.
- Jobs run back-to-back without reset, each with its own `(N, K, M, s)`.

### Highlights

- **No partial-sum memory.** Every PE keeps its 24-bit sum for the whole `K × K` window, so even `K = 16` (256 MACs per output) needs no accumulation across passes.
- **Self-timed drain.** Kernel packets and finished sums share one 24-bit vertical bus. A 4-bit director in each PE schedules its own drain, so no global drain control is routed across the array.
- **Zero-arbiter image reads.** Word-aligned image rows and a fixed lane-to-port assignment give conflict-free dual-port reads with no arbitration logic and no line buffers.
- **Overlapped execution.** Two tile passes can be in flight at once, large images start computing before they finish loading, and thin bottom tile rows are packed into a single pass.
- **Low power by construction.** Depth-1 clock gating on every large register group and on every SRAM port.
- **Two submitted builds from one RTL base:** Base, and an Overlapped-Jobs bonus build selected by a single `OVERLAPPED` macro.

---

## Results at a Glance

All figures are at the typical corner `nom_tt_025C_1v80`, `sky130A`, LibreLane 3.0.14. `p6` is the reference workload (`N=64, K=3` followed by `N=64, K=16`).

| Metric | Base | Overlapped (bonus) |
| :--- | ---: | ---: |
| Effective clock period | **8.716 ns** (114.7 MHz) | **9.630 ns** (103.8 MHz) |
| Area (std-cell + macros) | **1.1778 mm²** | **1.4657 mm²** |
| Total power | **11.27 mW** | **77.87 mW** |
| `p6` cycles | 21,206 | 21,108 |
| `p6` time | **0.1848 ms** | **0.2033 ms** |
| `p6` energy | **2.082 µJ** | **15.830 µJ** |
| OpenRAM macros | 3 | 4 |
| Route DRC / KLayout DRC / Magic DRC / LVS / Antenna / XOR | 0 / 0 / 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 / 0 / 0 |
| RTL regression (147 jobs) | 147/147 PASS | 147/147 PASS |
| Gate-level regression (147 jobs) | 147/147 PASS | 147/147 PASS |

The full report, including the benchmark breakdown, verification tables and tuning summary, is in [docs/metrics.md](docs/metrics.md).

---

## Architecture

### Dataflow

```mermaid
flowchart LR
    IN["in_data / in_valid / in_ready<br/>(32-bit, 4 px/word)"] --> LOADER["input_loader"]
    LOADER --> KSRAM[("kernel_sram")]
    LOADER --> ISRAM[("image_sram")]

    KSRAM --> KFEED["kernel_feeder<br/>(8× kernel_gate)"]
    ISRAM --> IREAD["image_reader +<br/>row_feeder"]

    KFEED --> SA["systolic_array<br/>(8×8 output-stationary)"]
    IREAD --> SA

    SA --> OSTAGE["output_stage<br/>(mux + 4× scaler + 4× shifter)"]
    OSTAGE --> OSRAM[("output_sram")]
    OSRAM --> OSTREAM["output_streamer"]
    OSTREAM --> OUT["out_data / out_valid / out_ready"]

    CTRL["controller<br/>job FSM · tile scheduler · pass overlap"] -.-> LOADER & IREAD & KFEED & OSTAGE & OSTREAM

    style SA fill:#111B33,stroke:#818CF8,color:#FFFFFF
    style CTRL fill:#0D1117,stroke:#38BDF8,color:#E2E8F0
    style OSTAGE fill:#0D1117,stroke:#34D399,color:#E2E8F0
    style KSRAM fill:#0D1117,stroke:#F59E0B,color:#E2E8F0
    style ISRAM fill:#0D1117,stroke:#F59E0B,color:#E2E8F0
    style OSRAM fill:#0D1117,stroke:#F59E0B,color:#E2E8F0
```

### Pipeline stages

| Stage | Modules | Role |
| :--- | :--- | :--- |
| Input path | `input_loader`, `kernel_sram`, `image_sram` | Accepts the packed stream, stores the kernel densely and re-aligns image rows so each starts on a word boundary |
| Feeding | `image_reader`, `row_feeder`, `kernel_feeder`, `kernel_gate` | Produces pixel streams skewed 1 cycle per row and weight streams skewed 2 cycles per column so operands meet in the right PE on the right cycle |
| Compute core | `systolic_array`, `pe`, `fast_arith` | 64 MACs per cycle using fused carry-save trees; sums stay in the PEs and drain themselves |
| Output path | `mux_director`, `output_stage`, `scaler`, `shifter`, `output_sram`, `output_streamer` | Scales, rounds, saturates, buffers completed 8-row blocks in a ping-pong SRAM and repacks pixels into dense 32-bit words under arbitrary back-pressure |
| Control and top | `controller`, `conv_accel`, `hold_delay`, `clk_gate` | Job acceptance, tile scheduling, output addressing, clocking and port-level timing fixes |

---

## Key Design Decisions

| Decision | Why |
| :--- | :--- |
| Output-stationary 8×8 array | Eliminates partial-sum traffic; the maximum sum `16² × 255² = 0xFE0100` fits in 24 bits |
| In-band `8'hFF` packet tag | A real sum never has `0xFF` in its top byte, so kernel packets and sums can share one bus |
| Fused 9-row Dadda MAC with a Brent-Kung adder | One carry-propagate stage per MAC and zero extra pipeline flip-flops (a pipelined PE would add 1,024) |
| Word-aligned image rows, 16-word stride | Address is `{row[4:0], word[3:0]}`; port A always serves PE rows 0..3 and port B rows 4..7 |
| Stall-free passes | The controller checks resources before starting a pass, so no stall wiring reaches the 64 PEs |
| 4 scaler lanes instead of 8 | The drain delivers two 8-cycle column bursts, so one lane group is time-shared at no cost |
| Depth-1 clock gating (103 ICGs) | Idle registers and SRAM ports do not toggle; one gate per array row instead of 64 shortens clock-tree synthesis |
| Delay cells only on input ports | Closes slow-corner hold without inflating internal hold buffers |

The rationale and cycle-level derivations are in the [subsystem documents](#documentation).

---

## Interactive Simulator

An interactive cycle-accurate browser simulator lives in [`sim/`](./sim/index.html) (covering the systolic wavefront, PE Dadda MAC, memory schedule, output pipeline, and controller overlap). Launch it live via [GitHub Pages](https://habibamahmoud2005.github.io/Convolution-Accelerator/) or locally with `python3 -m http.server -d sim 8000`.

---

## Base and Overlapped Builds

Both builds share the same 20 RTL files and identical top-level ports. The only difference is the `OVERLAPPED` preprocessor macro, which affects `controller.v`.

| | Base | Overlapped (bonus) |
| :--- | :--- | :--- |
| File list | `rtl/files.f` | `rtl/files_overlapped.f` (adds `+define+OVERLAPPED`) |
| Flow configuration | `config/config.json` | `config/config_overlapped.json` |
| Signoff output | `final/` | `final_overlapped/` |
| `ready` | High only while idle | Rises early so the next job preloads while the current one finishes |
| Next-job preload | Not present | 1-deep pending slot, dual-bank kernel SRAM, image-macro ping-pong |

Outputs always leave in job order and each job still ends with its own 1-cycle `done`. Details: [docs/06_bonus_overlapped_edits.md](docs/06_bonus_overlapped_edits.md).

---

## Project Structure

```text
Convolution-Accelerator/
├── rtl/                         # Verilog-2005 sources
│   ├── files.f                  # Base build file list
│   ├── files_overlapped.f       # Overlapped build file list (+define+OVERLAPPED)
│   ├── conv_accel.v             # Top module
│   ├── controller.v             # Job FSM, tile scheduler, overlap logic
│   ├── input_loader.v           # Stream unpacking and row alignment
│   ├── kernel_sram.v, image_sram.v, output_sram.v
│   ├── image_reader.v, row_feeder.v, kernel_feeder.v, kernel_gate.v
│   ├── pe.v, systolic_array.v, fast_arith.v
│   ├── mux_director.v, output_stage.v, scaler.v, shifter.v, output_streamer.v
│   └── clk_gate.v, hold_delay.v
│
├── tb/                          # Unit, subsystem and full-chip testbenches
├── tests/
│   ├── public/                  # Public test suites (p1 … p6)
│   └── mine/                    # Custom suites (edge, sweep, stall and stress cases)
│
├── config/                      # LibreLane configuration
│   ├── config.json              # Base flow
│   ├── config_overlapped.json   # Overlapped flow
│   └── lib/                     # Patched OpenRAM .lib copies
│
├── final/                       # Base signoff package
├── final_overlapped/            # Overlapped signoff package
├── sim/                         # Interactive browser simulator
├── assets/                      # Layout render, waveform & diagrams
├── results/tuning_log.md        # PnR run tracker
├── docs/                        # Documentation (see below)
└── Makefile                     # Test, metrics and logging targets
```

---

## Getting Started

### Prerequisites

| Tool | Used for |
| :--- | :--- |
| Icarus Verilog 13 (`iverilog`, `vvp`) | RTL and gate-level simulation |
| LibreLane 3.0.14 with the `sky130A` PDK (including `sky130_sram_macros`) | RTL-to-GDS flow |
| Python 3 and `make` | Test runners and metric extraction |

### Run the unit and subsystem testbenches

```bash
make unit
```

Each testbench prints `ALL TESTS PASSED` on success.

### Run a testbench by hand

The SRAM wrappers instantiate the PDK macros and `clk_gate`, so include them in the compile:

```bash
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"

iverilog -g2005 -s tb_output_sram -o tb_out_sram.vvp \
    rtl/clk_gate.v rtl/output_sram.v tb/tb_output_sram.v $MACROS
vvp -n tb_out_sram.vvp
```

### Choose a build

```bash
# Base
iverilog -g2005 -f rtl/files.f ...

# Overlapped (the file list already carries +define+OVERLAPPED)
iverilog -g2005 -f rtl/files_overlapped.f ...
```

### Generate the metric reports

```bash
make metrics        # Base report
make metrics-ovl    # Overlapped report
```

### Log a PnR run

```bash
make log-run NOTE="short note"
git add results/tuning_log.md && git commit -m "tune: log run" && git push
```

---

## Interface

### Ports

| Group | Port | Dir | Width | Behaviour |
| :--- | :--- | :---: | :---: | :--- |
| Clock / reset | `clk`, `rst_n` | in | 1 | Rising edge; asynchronous active-low reset |
| Configuration | `cfg_image_size` (`N`), `cfg_kernel_size` (`K`), `cfg_scale` (`M`), `cfg_shift` (`s`) | in | 7, 5, 8, 5 | Sampled on the accept edge `start && ready` |
| Job control | `start`, `ready`, `done` | in, out, out | 1 | `start` is held until accepted; `done` is a 1-cycle pulse after the last output word |
| Input stream | `in_data`, `in_valid`, `in_ready` | in, in, out | 32, 1, 1 | Kernel words (`⌈K²/4⌉`) then image words (`⌈N²/4⌉`), first pixel in bits `[7:0]` |
| Output stream | `out_data`, `out_valid`, `out_ready` | out, out, in | 32, 1, 1 | `⌈S²/4⌉` words, row-major, arbitrary `out_ready` stalls |

### Job sequence

1. Hold `start` high with the configuration. The job is accepted when `ready` is high.
2. Send the kernel words, then the image words, honouring `in_ready`.
3. Read output words whenever `out_valid` is high, driving `out_ready` as needed.
4. Wait for the `done` pulse. In the Base build, `ready` returns the cycle after `done`.

---

## Verification

| Level | Scope | Result |
| :--- | :--- | :---: |
| Unit and subsystem | `tb_pe`, `tb_systolic_array`, `tb_input_loader`, `tb_input_srams`, `tb_image_reader`, `tb_feeders`, `tb_input_to_array`, `tb_scaler`, `tb_output_stage`, `tb_output_sram`, `tb_output_streamer` | 11/11 PASS |
| Full-chip RTL | 147 jobs across 25 suites with a protocol monitor (`tb_top_monitor`) | 147/147 PASS, 0 monitor errors |
| Gate-level | Same 147 jobs on the post-layout netlist | 147/147 PASS, cycle-exact with RTL |
| Arithmetic | MAC, multiplier and adders against behavioural `*` and `+`, all 65,536 `(a, b)` pairs × 4 operand patterns | 0 mismatches |

Custom suites in `tests/mine/` cover every output size `S = 1..63`, `N mod 4 ≠ 0`, all shifts `0..31` and scales `1..255`, maximum accumulation (`0xFE0100` with a 33-bit scaler intermediate), heavy input and output stalls, and back-to-back mixed-size jobs.

<div align="center">
<img src="./assets/waveform-snapshot-p1.svg" width="100%" alt="RTL waveform snapshot of tests/public/p1 showing load/compute/pass overlap"/>
<br/>
<sub><i>RTL VCD waveform snapshot on <code>tests/public/p1</code> showing compute-during-load overlap, inter-pass overlap, and ping-pong output streaming.</i></sub>
</div>

---

## Physical Implementation

Both builds are hardened with LibreLane 3.0.14 on `sky130A`, using the flow's default constraints (no custom SDC) and OpenRAM macros for all bulk storage.

```bash
librelane config/config.json              # Base
librelane config/config_overlapped.json   # Overlapped
```

<div align="center">
<img src="./assets/chip-layout-base.png" width="90%" alt="Signed-off SKY130A layout of conv_accel Base build rendered from final/def/conv_accel.def"/>
<br/>
<sub><i>Signed-off Base build silicon layout rendered from <code>final/def/conv_accel.def</code> (3 OpenRAM macros, 8×8 systolic core, and routed metal stack).</i></sub>
</div>

<br/>

| Check | Base | Overlapped |
| :--- | :---: | :---: |
| Detailed-route DRC | 0 | 0 |
| KLayout DRC | 0 | 0 |
| Magic DRC | 0 | 0 |
| Netgen LVS | 0 | 0 |
| Antenna (nets / pins) | 0 / 0 | 0 / 0 |
| GDS XOR | 0 | 0 |

Notes:

- **OpenRAM library fix.** Local copies of the macro `.lib` files in `config/lib/` raise `max_transition` on the address and mask pins from 0.04 to 0.5 ns to avoid `RSZ-0090`.
- **Magic DRC on macros.** The flow substitutes the PDK's Magic macro abstracts so standard cells and macro connections are checked with zero errors; KLayout checks the full un-abstracted GDS independently.
- **Timing closure aids.** Hold delay cells on the input ports, a delayed and buffered reset tree, and a self-clearing array clock enable.

The tuning history is summarised in [docs/metrics.md](docs/metrics.md) and tracked run by run in [results/tuning_log.md](results/tuning_log.md).

---

## Documentation

| Document | Content |
| :--- | :--- |
| [docs/metrics.md](docs/metrics.md) | Final PPA scorecards, signoff, verification summary and tuning summary |
| [docs/01_input_path.md](docs/01_input_path.md) | Input loader, row re-alignment, image and kernel SRAM |
| [docs/02_output_path.md](docs/02_output_path.md) | Drain selection, scaling and saturation, output SRAM, output streamer |
| [docs/03_controller_and_top.md](docs/03_controller_and_top.md) | Controller, pass scheduling, aggregation, top-level integration |
| [docs/04_feeding_computation.md](docs/04_feeding_computation.md) | Image and kernel feeders and the cycle-exact alignment proof |
| [docs/05_compute_core.md](docs/05_compute_core.md) | Systolic array, PE, director-based drain, arithmetic units |
| [docs/06_bonus_overlapped_edits.md](docs/06_bonus_overlapped_edits.md) | Everything specific to the Overlapped build |
| [docs/memory_subsystem.md](docs/memory_subsystem.md) | SRAM wrappers, macros, timing contract and testbenches |
| [docs/optimizations.md](docs/optimizations.md) | Optimisation plan: cycles, clock period, power |

---

## Team

Computer Engineering Department, Cairo University — CMPG307, VLSI Design, Fall 2026.

<div align="center">
<table>
<tr>
<td align="center"><a href="https://github.com/HabibaMahmoud2005"><img src="https://github.com/HabibaMahmoud2005.png?size=120" width="76" height="76" alt="Habiba Mahmoud"/><br/><sub><b>Habiba Mahmoud</b></sub></a><br/><sub><code>@HabibaMahmoud2005</code></sub></td>
<td align="center"><a href="https://github.com/Ali-Tharwat8"><img src="https://github.com/Ali-Tharwat8.png?size=120" width="76" height="76" alt="Ali Tharwat"/><br/><sub><b>Ali Tharwat Ali Ahmed</b></sub></a><br/><sub><code>@Ali-Tharwat8</code></sub></td>
<td align="center"><a href="https://github.com/mariamramadan0306"><img src="https://github.com/mariamramadan0306.png?size=120" width="76" height="76" alt="Mariam Ramadan"/><br/><sub><b>Mariam Ramadan</b></sub></a><br/><sub><code>@mariamramadan0306</code></sub></td>
<td align="center"><a href="https://github.com/Youssef-Afify"><img src="https://github.com/Youssef-Afify.png?size=120" width="76" height="76" alt="Youssef Afify"/><br/><sub><b>Youssef Afify</b></sub></a><br/><sub><code>@Youssef-Afify</code></sub></td>
</tr>
</table>
</div>

| Member | Contributions | GitHub |
| :--- | :--- | :--- |
| Habiba Mahmoud | Overall architecture, output subsystem, optimization, and PPA tuning | [@HabibaMahmoud2005](https://github.com/HabibaMahmoud2005) |
| Ali Tharwat Ali Ahmed | Overall architecture, simulation, input subsystem, optimization, and PPA tuning | [@Ali-Tharwat8](https://github.com/Ali-Tharwat8) |
| Mariam Ramadan | Overall architecture, input subsystem, optimization, and PPA tuning | [@mariamramadan0306](https://github.com/mariamramadan0306) |
| Youssef Afify | Overall architecture, simulation, output subsystem, optimization, and PPA tuning | [@Youssef-Afify](https://github.com/Youssef-Afify) |

---

<p align="center"><i>conv_accel — an output-stationary systolic convolution accelerator, from RTL to GDSII on sky130A.</i></p>
