<div align="center">

<img src="./assets/banner.svg" width="100%" alt="2D CONVOLUTION ACCELERATOR (conv_accel)"/>

<a href="https://github.com/HabibaMahmoud2005/Convolution-Accelerator">
<img src="https://readme-typing-svg.demolab.com?font=JetBrains+Mono&weight=600&size=20&pause=1100&color=818CF8&center=true&vCenter=true&width=900&height=36&lines=8x8+Output-Stationary+Systolic+Array+%7C+RTL-to-GDSII+on+SkyWater+SKY130A;1.1778+mm%C2%B2+PPA+Area+%7C+114.7+MHz+(8.716+ns)+%7C+11.27+mW+%7C+2.082+%C2%B5J+(p6);0+DRC+%7C+0+LVS+%7C+0+Antenna+%7C+0+XOR+%7C+147%2F147+RTL+%26+Gate-Level+PASS" alt="Typing animation"/>
</a>

<br/>

<img src="https://img.shields.io/badge/HDL-Verilog--2005-818CF8?style=for-the-badge" alt="Verilog-2005"/>
<img src="https://img.shields.io/badge/PDK-SkyWater%20SKY130A-38BDF8?style=for-the-badge" alt="SKY130A"/>
<img src="https://img.shields.io/badge/Flow-LibreLane%203.0.14-A78BFA?style=for-the-badge" alt="LibreLane"/>
<img src="https://img.shields.io/badge/Signoff-0%20DRC%20%7C%200%20LVS%20%7C%200%20Antenna-34D399?style=for-the-badge" alt="Signoff Clean"/>
<img src="https://img.shields.io/badge/GLS-147%2F147%20Jobs%20PASS-F59E0B?style=for-the-badge" alt="147/147 GLS Pass"/>
<br/>
<a href="https://habibamahmoud2005.github.io/Convolution-Accelerator/"><img src="https://img.shields.io/badge/%E2%96%B6%20Launch%20Live%20Interactive%20Simulator-GitHub%20Pages-10B981?style=for-the-badge" alt="Launch Live Interactive Simulator"/></a>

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

**[Overview](#overview) · [Live Simulator](#simulator) · [Signed-Off Chip Layout](#layout) · [PPA Scorecard](#results) · [Architecture](#architecture) · [Waveform Snapshot](#waveform) · [Base vs Overlapped](#builds) · [Getting Started](#quickstart) · [Verification](#verification) · [Docs](#docs) · [Team](#team)**

<br/>

<img src="./assets/systolic-array-sim.svg" width="100%" alt="8x8 Output-Stationary Systolic Array Animated Dataflow Simulation"/>

</div>

---

<a id="overview"></a>
## Overview

A streaming **2D Convolution Accelerator (`conv_accel`)** for unsigned 8-bit images built around an **8×8 output-stationary systolic array**, designed for **CMPG307 (VLSI Design, Fall 2026)** at the Computer Engineering Department, Cairo University, and hardened from Verilog-2005 RTL to a **signoff-clean GDSII layout** on **SkyWater SKY130A** using **LibreLane 3.0.14**.

Given an `N × N` image (`N ∈ [16..64]`) and an unflipped `K × K` kernel (`K ∈ [2..16]`), the accelerator computes stride-1, no-padding 2D convolution (`S = N − K + 1`) with fixed-point requantization (`M ∈ [1..255]`, `s ∈ [0..31]`, round-half-up, unsigned 8-bit clamping `[0..255]`) over a 32-bit valid/ready stream (4 packed pixels/word), running back-to-back jobs without reset.

### Engineering Highlights
- **Zero partial-sum memory:** Every PE holds its 24-bit sum across the entire `K × K` window (`16² × 255² = 0xFE0100 < 2²⁴`), eliminating cross-pass accumulation.
- **Self-timed in-band drain:** Kernel packets (`8'hFF` tag) and 24-bit sums share one vertical bus; a 4-bit director inside each PE schedules drain locally with zero global drain routing.
- **Fused Dadda MAC + Brent-Kung adder (`fast_arith.v`):** Single carry-propagate stage per MAC with zero extra pipeline flip-flops.
- **Conflict-free dual-port reads & 3-macro Ring Image SRAM:** Word-aligned 16-word-stride image rows give zero-arbiter reads; the Base build packs image buffering into a single `2 KB` OpenRAM ring macro (`3` macros total vs `4` in Overlapped).
- **Overlapped execution & 103 Depth-1 ICGs:** Compute starts while large images finish loading, two tile passes overlap in flight, thin bottom tile rows pack together, and every large register group + SRAM port is clock-gated.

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
## Signed-Off PPA Scorecard (`nom_tt_025C_1v80`)

All figures are extracted from `final/metrics.json` and `final_overlapped/metrics.json` (SkyWater `sky130A`, LibreLane `3.0.14`, default flow constraints, no custom SDC). `p6` is the reference workload (`N=64, K=3` followed by `N=64, K=16`).

| Metric | Base (`final/`) | Overlapped Bonus (`final_overlapped/`) |
| :--- | ---: | ---: |
| **Effective Clock Period** | **8.716 ns** (`114.73 MHz`) | **9.630 ns** (`103.84 MHz`) |
| **PPA Area** *(std-cell + macros)* | **1.1778 mm²** (`0.5119 + 0.6660`) | **1.4657 mm²** (`0.5152 + 0.9505`) |
| **Die Area / Core Area** | `2.400 mm²` / `2.347 mm²` | `2.400 mm²` / `2.347 mm²` |
| **Standard Cells / Flip-Flops** | `83,001` cells · `5,458` FFs | `79,125` cells · `5,544` FFs |
| **OpenRAM Macros** | **3** (`1K K` + `1K Out` + `2K Img Ring`) | **4** (`1K K` + `1K Out` + `2×2K Img`) |
| **Total Power** | **11.27 mW** | **77.87 mW** |
| **`p6` Cycles / Time** | `21,206` cyc · **0.1848 ms** | `21,108` cyc · **0.2033 ms** |
| **`p6` Energy** | **2.082 µJ** | **15.830 µJ** |
| **Total Wirelength / Worst IR Drop** | `1.575 m` · `0.953 mV` | `1.711 m` · `1.708 mV` |
| **DRC (Route / KLayout / Magic) · LVS · Antenna · XOR** | **0 / 0 / 0 · 0 · 0 · 0** | **0 / 0 / 0 · 0 · 0 · 0** |
| **RTL & Post-PnR GLS Regression** | **147/147 PASS** | **147/147 PASS** |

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
## Microarchitecture & Dataflow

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

| Stage | RTL Modules | Responsibility |
| :--- | :--- | :--- |
| **Input Path** | `input_loader.v`, `kernel_sram.v`, `image_sram.v` | Unpacks 32-bit stream, stores kernel densely, aligns image rows to 16-word stride |
| **Feeding** | `image_reader.v`, `row_feeder.v`, `kernel_feeder.v`, `kernel_gate.v` | Generates 1-cycle/row pixel skew and 2-cycle/column weight skew for systolic wavefront |
| **Compute Core** | `systolic_array.v`, `pe.v`, `fast_arith.v` | 64 fused Dadda/Brent-Kung MACs/cycle with self-timed in-band `8'hFF` drain |
| **Output Path** | `mux_director.v`, `output_stage.v`, `scaler.v`, `shifter.v`, `output_sram.v`, `output_streamer.v` | 4 time-shared requantization lanes, ping-pong 2×8-row SRAM, arbitrary-stall packer |
| **Control & Signoff** | `controller.v`, `conv_accel.v`, `clk_gate.v`, `hold_delay.v` | FSM, pass/load overlap, row aggregation, 103 depth-1 ICGs, input-port hold closure |

---

<a id="simulator"></a>
## Interactive Cycle-Accurate Simulator (Live in Browser)

Explore the entire `conv_accel` datapath cycle-by-cycle directly in your browser — no Verilog tools required:

<div align="center">
<a href="https://habibamahmoud2005.github.io/Convolution-Accelerator/">
<img src="https://img.shields.io/badge/%E2%96%B6%20OPEN%20LIVE%20SIMULATOR-habibamahmoud2005.github.io%2FConvolution--Accelerator-10B981?style=for-the-badge" alt="Open Live Interactive Simulator"/>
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
## Base vs Overlapped Builds

Both builds compile from the exact same 20 Verilog-2005 files and identical fixed top-level port list, toggled by a single `+define+OVERLAPPED` macro in `controller.v`:

| Property | Base Build | Overlapped Bonus Build |
| :--- | :--- | :--- |
| **File list / Config** | `rtl/files.f` · `config/config.json` | `rtl/files_overlapped.f` · `config/config_overlapped.json` |
| **Signoff package** | [`final/`](./final) | [`final_overlapped/`](./final_overlapped) |
| **`ready` behavior** | High only while idle | Rises early to preload the next job while the current job finishes |
| **Memory architecture** | 3 macros (`2 KB` ring image SRAM) | 4 macros (dual-bank kernel + ping-pong image macros, 1-deep pending slot) |

---

<a id="quickstart"></a>
## Getting Started & Build Commands

### Prerequisites
- **Icarus Verilog 13** (`iverilog`, `vvp`) · **LibreLane 3.0.14** + `sky130A` PDK (`sky130_sram_macros`) · **Python 3** & `make`

```bash
# Run all 11 unit & subsystem testbenches
make unit

# Generate full PPA & signoff reports
make metrics          # Base -> results/metrics.md
make metrics-ovl      # Overlapped -> results/metrics_overlapped.md

# Harden RTL-to-GDSII with LibreLane 3.0.14
librelane config/config.json              # Base (3 macros, 1.1778 mm²)
librelane config/config_overlapped.json   # Overlapped bonus (4 macros, 1.4657 mm²)

# Log a PnR run into results/tuning_log.md
make log-run NOTE="short description"
```

---

<a id="verification"></a>
## Verification Summary

| Verification Level | Coverage & Test Suites | Result |
| :--- | :--- | :---: |
| **Unit & Subsystem (11 TBs)** | `tb_pe`, `tb_systolic_array`, `tb_input_loader`, `tb_input_srams`, `tb_image_reader`, `tb_feeders`, `tb_input_to_array`, `tb_scaler`, `tb_output_stage`, `tb_output_sram`, `tb_output_streamer` | **11 / 11 PASS** |
| **Full-Chip RTL** | 147 jobs across 25 suites (`tests/public` + `tests/mine`) + `tb_top_monitor` | **147 / 147 PASS · 0 errors** |
| **Post-PnR Gate-Level (GLS)** | Same 147 jobs on post-layout netlists (`final/nl/` & `final_overlapped/nl/`) | **147 / 147 PASS (cycle-exact)** |
| **Exhaustive Arithmetic** | Fused Dadda MAC, scaler & adders across all `65,536` `(a, b)` pairs × 4 patterns | **0 mismatches** |

---

<a id="docs"></a>
## Deep-Dive Documentation

| Document | Topic |
| :--- | :--- |
| [docs/metrics.md](./docs/metrics.md) | Full PPA scorecards, signoff tables, benchmark breakdown & tuning trajectory |
| [docs/design.md](./docs/design.md) | Complete end-to-end architectural design document |
| [docs/01_input_path.md](./docs/01_input_path.md) · [docs/02_output_path.md](./docs/02_output_path.md) | Input loader/SRAMs & output scaling/ping-pong streaming |
| [docs/03_controller_and_top.md](./docs/03_controller_and_top.md) · [docs/04_feeding_computation.md](./docs/04_feeding_computation.md) | Controller scheduling, overlap proofs & systolic wavefront alignment |
| [docs/05_compute_core.md](./docs/05_compute_core.md) · [docs/06_bonus_overlapped_edits.md](./docs/06_bonus_overlapped_edits.md) | PE microarchitecture, Dadda MAC & Overlapped bonus build |
| [docs/memory_subsystem.md](./docs/memory_subsystem.md) · [docs/optimizations.md](./docs/optimizations.md) | OpenRAM contracts, power/area/cycle optimizations & [results/tuning_log.md](./results/tuning_log.md) |

---

<a id="team"></a>
## Team

<div align="center">
<table>
<tr>
<td align="center"><a href="https://github.com/HabibaMahmoud2005"><img src="https://github.com/HabibaMahmoud2005.png?size=96" width="64" height="64" alt="Habiba Mahmoud"/><br/><sub><b>Habiba Mahmoud</b></sub></a><br/><sub><code>@HabibaMahmoud2005</code><br/>Architecture · Output · Opt &amp; PPA</sub></td>
<td align="center"><a href="https://github.com/Ali-Tharwat8"><img src="https://github.com/Ali-Tharwat8.png?size=96" width="64" height="64" alt="Ali Tharwat"/><br/><sub><b>Ali Tharwat</b></sub></a><br/><sub><code>@Ali-Tharwat8</code><br/>Architecture · Sim · Input &amp; PPA</sub></td>
<td align="center"><a href="https://github.com/mariamramadan0306"><img src="https://github.com/mariamramadan0306.png?size=96" width="64" height="64" alt="Mariam Ramadan"/><br/><sub><b>Mariam Ramadan</b></sub></a><br/><sub><code>@mariamramadan0306</code><br/>Architecture · Input &amp; PPA</sub></td>
<td align="center"><a href="https://github.com/Youssef-Afify"><img src="https://github.com/Youssef-Afify.png?size=96" width="64" height="64" alt="Youssef Afify"/><br/><sub><b>Youssef Afify</b></sub></a><br/><sub><code>@Youssef-Afify</code><br/>Architecture · Sim · Output &amp; PPA</sub></td>
</tr>
</table>
</div>

---

<div align="center">
<sub>CMPG307 VLSI Design · Computer Engineering Department, Cairo University (Fall 2026) · RTL-to-GDSII on SkyWater SKY130A</sub>
</div>
