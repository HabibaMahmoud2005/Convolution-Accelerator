<div align="center">

<img src="./assets/banner.svg" width="100%" alt="2D CONVOLUTION ACCELERATOR (conv_accel)"/>

<a href="https://github.com/HabibaMahmoud2005/Convolution-Accelerator">
<img src="https://readme-typing-svg.demolab.com?font=JetBrains+Mono&weight=600&size=20&pause=1100&color=818CF8&center=true&vCenter=true&width=900&height=36&lines=8x8+Output-Stationary+Systolic+Array+%7C+RTL-to-GDSII+on+SkyWater+SKY130A;1.1778+mm%C2%B2+PPA+Area+%7C+114.7+MHz+(8.716+ns)+%7C+11.27+mW+%7C+2.082+%C2%B5J+(p6);0+DRC+%7C+0+LVS+%7C+0+Antenna+%7C+0+XOR+%7C+147%2F147+RTL+%26+Gate-Level+PASS" alt="Typing animation"/>
</a>

<br/>

<img src="./assets/badges.svg" width="90%" alt="Verilog-2005 · SkyWater SKY130A · LibreLane 3.0.14 · 0 DRC/LVS/Antenna · 147/147 GLS PASS"/>

<br/><br/>

<a href="https://habibamahmoud2005.github.io/Convolution-Accelerator/">
<img src="./assets/launch-sim-btn.svg" width="380" alt="Launch Live Interactive Simulator"/>
</a>

<br/>

<table align="center">
<tr>
<td align="center"><h2>1.1778 mm²</h2><sub>Base PPA Area<br/>3 OpenRAM Macros</sub></td>
<td align="center"><h2>114.7 MHz</h2><sub>8.716 ns Effective<br/>Typical Corner</sub></td>
<td align="center"><h2>11.27 mW</h2><sub>Total Power<br/>103 Depth-1 ICGs</sub></td>
<td align="center"><h2>2.082 µJ</h2><sub>p6 Energy<br/>21,206 Cycles</sub></td>
<td align="center"><h2>147 / 147</h2><sub>RTL + Post-PnR GLS<br/>0/0/0/0/0/0 Signoff</sub></td>
</tr>
</table>

<br/>

**[Overview](#overview) · [Silicon Layout](#layout) · [Results](#results) · [Architecture](#architecture) · [Key Decisions](#decisions) · [Live Simulator](#simulator) · [Waveform](#waveform) · [Builds](#builds) · [Interface](#interface) · [Getting Started](#getting-started) · [Verification](#verification) · [Physical Impl](#physical-implementation) · [Docs](#documentation) · [Team](#team)**

<br/>

<img src="./assets/systolic-array-sim.svg" width="100%" alt="8x8 Output-Stationary Systolic Array Animated Dataflow Simulation"/>

</div>

---

<a id="overview"></a>
## Overview

A streaming 2D convolution accelerator (`conv_accel`) for unsigned 8-bit images, built around an **8×8 output-stationary systolic array**. Designed for **CMPG307 — VLSI Design (Fall 2026)**, Computer Engineering Department, Cairo University, and taken from Verilog-2005 RTL to a signed-off GDSII layout on **SkyWater `sky130A`** with **LibreLane 3.0.14**.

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
- **Low power by construction.** Depth-1 clock gating (103 ICGs) on every large register group and on every SRAM port.
- **Two submitted builds from one RTL base:** Base, and an Overlapped-Jobs bonus build selected by a single `OVERLAPPED` macro.

---

<a id="layout"></a>
## Signed-Off Silicon Layout (`final/def/conv_accel.def`)

Rendered directly from the signed-off post-PnR **`final/def/conv_accel.def`** (`61,198` placed logic cells, `373,431` routed `li1–met5` metal segments, `71` gold PDN power stripes, and all `3` SKY130 OpenRAM macros on a `1600 × 1500 µm` die):

<div align="center">
<img src="./assets/chip-layout-base.png" width="92%" alt="Signed-off SKY130A silicon layout of conv_accel Base build rendered directly from final/def/conv_accel.def"/>
<br/>
<sub><i><b>Submitted Base Chip Layout (<code>final/</code>):</b> 3-macro Ring architecture (1 KB Kernel SRAM top-left, 1 KB Ping-Pong Output SRAM top-right, 2 KB Image Ring SRAM bottom-center) flanking the 64-PE systolic core (8 × 8 physical PE clusters visible in center), Controller &amp; Loader (top-center), and 4-lane Output Stage (right).</i></sub>
</div>

---

<a id="results"></a>
## Results at a Glance

All figures are at the typical corner `nom_tt_025C_1v80`, `sky130A`, LibreLane 3.0.14 (extracted from `final/metrics.json` and `final_overlapped/metrics.json`). `p6` is the reference workload (`N=64, K=3` followed by `N=64, K=16`).

| Metric | Base (`final/`) | Overlapped Bonus (`final_overlapped/`) |
| :--- | ---: | ---: |
| Effective clock period | **8.716 ns** (`114.7 MHz`) | **9.630 ns** (`103.8 MHz`) |
| Area (std-cell + macros) | **1.1778 mm²** (`0.5119 + 0.6660`) | **1.4657 mm²** (`0.5152 + 0.9505`) |
| Die area / core area | `2.400 mm²` / `2.347 mm²` | `2.400 mm²` / `2.347 mm²` |
| Standard cells / flip-flops | `83,001` cells · `5,458` FFs | `79,125` cells · `5,544` FFs |
| Total power | **11.27 mW** | **77.87 mW** |
| `p6` cycles | `21,206` | `21,108` |
| `p6` time | **0.1848 ms** | **0.2033 ms** |
| `p6` energy | **2.082 µJ** | **15.830 µJ** |
| Total wirelength / worst IR drop | `1.575 m` · `0.953 mV` | `1.711 m` · `1.708 mV` |
| OpenRAM macros | **3** (`1K K` + `1K Out` + `2K Img Ring`) | **4** (`1K K` + `1K Out` + `2×2K Img`) |
| Route DRC / KLayout DRC / Magic DRC / LVS / Antenna / XOR | `0 / 0 / 0 / 0 / 0 / 0` | `0 / 0 / 0 / 0 / 0 / 0` |
| RTL regression (147 jobs) | **147/147 PASS** | **147/147 PASS** |
| Gate-level regression (147 jobs) | **147/147 PASS** | **147/147 PASS** |

The full report, including the benchmark breakdown, verification tables and tuning summary, is in [docs/metrics.md](docs/metrics.md).

<details>
<summary><b>Public Benchmark Breakdown (Base Build · <code>8.716 ns</code> · <code>11.27 mW</code>)</b></summary>

<br/>

| Test | Job (`N, K, M, s`) | Cycles | Time (µs) | Energy (nJ) | Status |
| :--- | :--- | ---: | ---: | ---: | :---: |
| `p1` | `N=16, K=3, M=1, s=0` | `271` | `2.36` | `26.6` | **PASS** |
| `p2` | `N=20, K=4, M=139, s=18` | `495` | `4.31` | `48.6` | **PASS** |
| `p3` | `N=32, K=13, M=193, s=22` | `2,336` | `20.36` | `229.4` | **PASS** |
| `p4` | 3 back-to-back jobs (`16/2`, `40/7`, `16/3`) | `3,292` | `28.69` | `323.3` | **PASS** |
| `p5` | `N=24, K=5, M=172, s=19` | `979` | `8.53` | `96.1` | **PASS** |
| `p6` | Job 0 (`N=64, K=3`) + Job 1 (`N=64, K=16`) | `21,206` | `184.83` | `2,082.3` | **PASS** |

</details>

---

<a id="architecture"></a>
## Architecture

### Dataflow

```mermaid
flowchart LR
    IN["32-bit Input Stream<br/>in_data / in_valid / in_ready<br/>(4 pixels/word)"] --> LOADER["input_loader.v<br/>Row Re-Alignment"]
    LOADER --> KSRAM[("kernel_sram.v<br/>1 KB OpenRAM")]
    LOADER --> ISRAM[("image_sram.v<br/>2 KB Ring / 4 KB Dual")]

    KSRAM --> KFEED["kernel_feeder.v<br/>8x Skewed kernel_gate"]
    ISRAM --> IREAD["image_reader.v<br/>+ row_feeder.v"]

    KFEED --> SA["systolic_array.v<br/>8x8 Output-Stationary PEs<br/>(pe.v + fast_arith.v Dadda MAC)"]
    IREAD --> SA

    SA --> OSTAGE["output_stage.v<br/>mux_director + 4x scaler/shifter<br/>Round-Half-Up & Clamp [0..255]"]
    OSTAGE --> OSRAM[("output_sram.v<br/>1 KB Ping-Pong 2x8 Rows")]
    OSRAM --> OSTREAM["output_streamer.v<br/>Dense 32-bit Packer"]
    OSTREAM --> OUT["32-bit Output Stream<br/>out_data / out_valid / out_ready"]

    CTRL["controller.v<br/>Job FSM · Pass Overlap · Aggregation<br/>clk_gate.v (103 ICGs) · hold_delay.v"] -.-> LOADER & IREAD & KFEED & OSTAGE & OSTREAM

    style SA fill:#111B33,stroke:#818CF8,color:#FFFFFF
    style CTRL fill:#0D1117,stroke:#38BDF8,color:#E2E8F0
    style OSTAGE fill:#0D1117,stroke:#34D399,color:#E2E8F0
    style KSRAM fill:#0D1117,stroke:#F59E0B,color:#E2E8F0
    style ISRAM fill:#0D1117,stroke:#F59E0B,color:#E2E8F0
    style OSRAM fill:#0D1117,stroke:#F59E0B,color:#E2E8F0
```

### Pipeline Stages

| Stage | Modules | Role |
| :--- | :--- | :--- |
| Input path | `input_loader`, `kernel_sram`, `image_sram` | Accepts the packed stream, stores the kernel densely and re-aligns image rows so each starts on a word boundary |
| Feeding | `image_reader`, `row_feeder`, `kernel_feeder`, `kernel_gate` | Produces pixel streams skewed 1 cycle per row and weight streams skewed 2 cycles per column so operands meet in the right PE on the right cycle |
| Compute core | `systolic_array`, `pe`, `fast_arith` | 64 MACs per cycle using fused carry-save trees; sums stay in the PEs and drain themselves |
| Output path | `mux_director`, `output_stage`, `scaler`, `shifter`, `output_sram`, `output_streamer` | Scales, rounds, saturates, buffers completed 8-row blocks in a ping-pong SRAM and repacks pixels into dense 32-bit words under arbitrary back-pressure |
| Control and top | `controller`, `conv_accel`, `hold_delay`, `clk_gate` | Job acceptance, tile scheduling, output addressing, clocking and port-level timing fixes |

---

<a id="decisions"></a>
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

<a id="simulator"></a>
## Interactive Cycle-Accurate Simulator (Live in Browser)

Explore the entire `conv_accel` datapath cycle-by-cycle directly in your browser — no Verilog tools required:

<div align="center">
<a href="https://habibamahmoud2005.github.io/Convolution-Accelerator/">
<img src="./assets/launch-sim-btn.svg" width="400" alt="Launch Live Interactive Simulator"/>
</a>
</div>

<br/>

| Simulator Lab | What You Can Inspect Interactively | Direct Link |
| :--- | :--- | :---: |
| **Big View Simulator (v2)** | Full 8×8 systolic wavefront, SRAM reads, tile passes & output stream | [Launch Live](https://habibamahmoud2005.github.io/Convolution-Accelerator/) · [`sim/index.html`](./sim/index.html) |
| **1. PE & Dadda CSA Lab** | Single PE 9-row Dadda carry-save MAC, Brent-Kung adder & 4-bit drain director | [Launch Live](https://habibamahmoud2005.github.io/Convolution-Accelerator/views/pe_internals.html) |
| **2. Memory & Row-Agg Lab** | 16-word stride alignment, 2 KB Ring Image SRAM & bottom-row packing | [Launch Live](https://habibamahmoud2005.github.io/Convolution-Accelerator/views/memory_schedule.html) |
| **3. 33-bit Output & FIFO Lab** | 4-lane time-shared scaler (`× M`), shifter (`>> s`), round-half-up & ping-pong SRAM | [Launch Live](https://habibamahmoud2005.github.io/Convolution-Accelerator/views/output_pipeline.html) |
| **4. Controller & Overlap Lab** | Job FSM, compute-during-load overlap, inter-pass overlap & Overlapped mode | [Launch Live](https://habibamahmoud2005.github.io/Convolution-Accelerator/views/controller_lab.html) |

> [!NOTE]
> Automatic deployment is configured via [`.github/workflows/deploy-pages.yml`](./.github/workflows/deploy-pages.yml). Once merged into `main`, enable **Settings → Pages → Source: GitHub Actions** once to activate the live URL (or run locally anytime via `python3 -m http.server -d sim 8000`).

---

<a id="waveform"></a>
## Real RTL Waveform Snapshot (`tests/public/p1`, 271 Cycles)

Captured directly from Icarus Verilog VCD (`tb_conv_accel + tb_top_monitor +vcd`) zoomed onto the **48-cycle window (`cyc 126..174`)** around **`blk_push[0]` (cycle 148, red cursor)** — showing three core hardware optimizations firing simultaneously:

<div align="center">
<img src="./assets/waveform-snapshot-p1.svg" width="100%" alt="48-cycle zoomed real RTL waveform snapshot from final optimized conv_accel VCD"/>
</div>

1. **Compute-during-load overlap (`cyc 126..144`):** `in_valid` / `in_ready` finishes streaming input words (`63cc97c7`) while `pix_valid` / `out_wr_en` is already draining Pass `(0,1)`.
2. **Inter-pass overlap (`cyc 146`):** `start_pass` pulses and `C0` flips `0 → 8` (`ir_busy` & `kf_busy` rise) *before* the previous pass finishes writing to `output_sram`.
3. **Ping-pong block handoff (`cyc 148 → 153`):** `blk_push` hands completed Block 0 to `output_streamer`, which immediately drives `out_valid` & `out_data` while the next tile runs in parallel.

---

<a id="builds"></a>
## Base and Overlapped Builds

Both builds share the same 20 RTL files and identical top-level ports. The only difference is the `OVERLAPPED` preprocessor macro, which affects `controller.v`.

| | Base | Overlapped (bonus) |
| :--- | :--- | :--- |
| File list | `rtl/files.f` | `rtl/files_overlapped.f` (adds `+define+OVERLAPPED`) |
| Flow configuration | `config/config.json` | `config/config_overlapped.json` |
| Signoff output | [`final/`](./final) | [`final_overlapped/`](./final_overlapped) |
| `ready` | High only while idle | Rises early so the next job preloads while the current one finishes |
| Next-job preload | Not present | 1-deep pending slot, dual-bank kernel SRAM, image-macro ping-pong |

Outputs always leave in job order and each job still ends with its own 1-cycle `done`. Details: [docs/06_bonus_overlapped_edits.md](docs/06_bonus_overlapped_edits.md).

---

<a id="interface"></a>
## Interface

### Ports

| Group | Port | Dir | Width | Behaviour |
| :--- | :--- | :---: | :---: | :--- |
| Clock / reset | `clk`, `rst_n` | in | 1 | Rising edge; asynchronous active-low reset |
| Configuration | `cfg_image_size` (`N`), `cfg_kernel_size` (`K`), `cfg_scale` (`M`), `cfg_shift` (`s`) | in | 7, 5, 8, 5 | Sampled on the accept edge `start && ready` |
| Job control | `start`, `ready`, `done` | in, out, out | 1 | `start` is held until accepted; `done` is a 1-cycle pulse after the last output word |
| Input stream | `in_data`, `in_valid`, `in_ready` | in, in, out | 32, 1, 1 | Kernel words (`⌈K²/4⌉`) then image words (`⌈N²/4⌉`), first pixel in bits `[7:0]` |
| Output stream | `out_data`, `out_valid`, `out_ready` | out, out, in | 32, 1, 1 | `⌈S²/4⌉` words, row-major, arbitrary `out_ready` stalls |

### Job Sequence

1. Hold `start` high with the configuration. The job is accepted when `ready` is high.
2. Send the kernel words, then the image words, honouring `in_ready`.
3. Read output words whenever `out_valid` is high, driving `out_ready` as needed.
4. Wait for the `done` pulse. In the Base build, `ready` returns the cycle after `done`.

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
├── sim/                         # Interactive cycle-accurate browser simulator
├── assets/                      # Layout render, waveform snapshot & diagrams
├── results/tuning_log.md        # PnR run tracker
├── docs/                        # Documentation (see below)
└── Makefile                     # Test, metrics and logging targets
```

---

<a id="getting-started"></a>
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

<a id="verification"></a>
## Verification

| Level | Scope | Result |
| :--- | :--- | :---: |
| Unit and subsystem | `tb_pe`, `tb_systolic_array`, `tb_input_loader`, `tb_input_srams`, `tb_image_reader`, `tb_feeders`, `tb_input_to_array`, `tb_scaler`, `tb_output_stage`, `tb_output_sram`, `tb_output_streamer` | **11/11 PASS** |
| Full-chip RTL | 147 jobs across 25 suites with a protocol monitor (`tb_top_monitor`) | **147/147 PASS, 0 monitor errors** |
| Gate-level | Same 147 jobs on the post-layout netlist (`final/nl/` & `final_overlapped/nl/`) | **147/147 PASS, cycle-exact with RTL** |
| Arithmetic | MAC, multiplier and adders against behavioural `*` and `+`, all 65,536 `(a, b)` pairs × 4 operand patterns | **0 mismatches** |

Custom suites in `tests/mine/` cover every output size `S = 1..63`, `N mod 4 ≠ 0`, all shifts `0..31` and scales `1..255`, maximum accumulation (`0xFE0100` with a 33-bit scaler intermediate), heavy input and output stalls, and back-to-back mixed-size jobs.

---

<a id="physical-implementation"></a>
## Physical Implementation

Both builds are hardened with LibreLane 3.0.14 on `sky130A`, using the flow's default constraints (no custom SDC) and OpenRAM macros for all bulk storage.

```bash
librelane config/config.json              # Base
librelane config/config_overlapped.json   # Overlapped
```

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

<a id="documentation"></a>
## Documentation

| Document | Content |
| :--- | :--- |
| [docs/metrics.md](docs/metrics.md) | Final PPA scorecards, signoff, verification summary and tuning summary |
| [docs/design.md](docs/design.md) | Complete end-to-end architectural design document |
| [docs/01_input_path.md](docs/01_input_path.md) | Input loader, row re-alignment, image and kernel SRAM |
| [docs/02_output_path.md](docs/02_output_path.md) | Drain selection, scaling and saturation, output SRAM, output streamer |
| [docs/03_controller_and_top.md](docs/03_controller_and_top.md) | Controller, pass scheduling, aggregation, top-level integration |
| [docs/04_feeding_computation.md](docs/04_feeding_computation.md) | Image and kernel feeders and the cycle-exact alignment proof |
| [docs/05_compute_core.md](docs/05_compute_core.md) | Systolic array, PE, director-based drain, arithmetic units |
| [docs/06_bonus_overlapped_edits.md](docs/06_bonus_overlapped_edits.md) | Everything specific to the Overlapped build |
| [docs/memory_subsystem.md](docs/memory_subsystem.md) | SRAM wrappers, macros, timing contract and testbenches |
| [docs/optimizations.md](docs/optimizations.md) | Optimisation plan: cycles, clock period, power |

---

<a id="team"></a>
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
