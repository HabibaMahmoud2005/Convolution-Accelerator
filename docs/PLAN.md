# Remaining Project Plan — `conv_accel` (CMPG307 VLSI)

> **Status**: **Phases 0, 1, 2 & 3 — COMPLETE**  
> **Deadline**: Sunday **20 Dec 2026, 23:59** (Submission) | Monday **21 Dec 2026** (Oral Discussion)

---

## Phase 1: Spec & FAQ Compliance (Base vs. Overlapped Split) — COMPLETE

Per `docs/project.pdf` and the Project FAQ (Dec 15), the **Base** design (`ready == 1` only while idle) is graded for Correctness + PPA, and the **Overlapped** design (`+define+OVERLAPPED`) is submitted beside it in the same repo for the +3 Bonus.

- [x] **1.1 Gate Multi-Job Preload in `rtl/controller.v` behind `` `ifdef OVERLAPPED ``**
- [x] **1.2 Create Overlapped Build Files (`rtl/files_overlapped.f`, `config/config_overlapped.json`)**
- [x] **1.3 Verify Both Builds in RTL Simulation (public + stress tests, 0 monitor errors, Base `ready`-only-when-idle verified)**

---

## Phase 2: Documentation Suite (Markdown → LaTeX → Unified Journey HTML) — COMPLETE

- [x] **2.1 Core Engineering Documents** (`docs/design.md`, `docs/architecture/{base_design,optimizations,overlapped_design}.md` + 4 Overleaf-ready `.tex` in `docs/architecture/tex/`)
- [x] **2.2 5-Stage Guided Learning Journey** (`docs/journey/01..05_{flow,code}.md` + 10 standalone `.tex` + `journey_master.tex` book in `docs/journey/tex/`)
- [x] **2.3 Unified Offline Interactive Hub** (`docs/journey/index.html` + modular `assets/{style.css,app.js,journey_data.js}`) & single-source-of-truth builder (`make docs` → `scripts/build_docs.py`)
- [x] **2.4 Cleaned up superseded `docs/Optimizations.md` and `docs/optimizations/`**

---

## Phase 3: Modular Cycle-Accurate Web Simulator (`sim/`) — COMPLETE

- [x] **3.1 Shared Core & Theme**: `sim/css/theme.css` (Golden Obsidian), `sim/js/rtl_engine.js` (verified 1:1 cycle-accurate to Verilog RTL on `p1`, `p2`, `p3`, `p4`, `p6` with 0 gold mismatches), `sim/js/presets.js` (5 built-in presets + `.in` loader)
- [x] **3.2 Big-View Full-Chip Simulator**: `sim/index.html` + `sim/js/big_view.js` (full datapath, clickable 8×8 PE array, live ICG & SRAM telemetry, Base vs. Overlapped toggle & batch cycle table)
- [x] **3.3 Linked Deep-Dive Sub-Simulators**: `sim/views/pe_internals.html` (Dadda CSA + KS24 + Director + ICG), `sim/views/memory_schedule.html` (Port A/B zero-arbiter + 6 KB SRAM + Row-Agg `map_lane`), `sim/views/output_pipeline.html` (`mux_director` + 33-bit 2-stage scaler + ping-pong SRAM + 4-entry credit FIFO)
- [x] **3.4 Removed legacy monolithic `simulator_v2.html`**

---

## Phase 4: Synthesis, Full RTL-to-GDS Flow, GLS & Final Handoff

- [ ] **4.1 Run LibreLane 3.0.14 Full Flow (Base & Overlapped)**
  - Run `make flow` (`config/config.json`) → verify clean DRC (KLayout/Route), LVS, Antenna, XOR, and typical-corner setup timing.
  - Run `make flow-ovl` (`config/config_overlapped.json`) → verify clean flow.
- [ ] **4.2 Package `final/` and `final_overlapped/` (FAQ Dec 13)**
  - Run `make package RUN=<base_run_dir>` and `make package-ovl RUN=<ovl_run_dir>` (strips `odb/`, `mag/`, `mag_gds/`, `klayout_gds/`; gzips `gds/conv_accel.gds`).
- [ ] **4.3 Zero-Delay Gate-Level Simulation (GLS)**
  - Run `make gls-all` (Base `final/nl/conv_accel.nl.v` on `tests/public` + `tests/mine`).
  - Run `make gls-ovl-all` (Overlapped `final_overlapped/nl/conv_accel.nl.v` on `tests/public` + `tests/mine`).
- [ ] **4.4 Final Metrics, Submission Audit & Team Handoff**
  - Run `make metrics` & `make metrics-ovl` and update `docs/design.md` + `docs/architecture/*.md` (and `.tex`) with the final post-PnR numbers.
  - Run `make check-sub` → **0 FAILs**.
  - Hand off to the team for oral-defense walkthrough and final `CLOCK_PERIOD` / floorplan tuning before zipping `<team ID>.zip`.
