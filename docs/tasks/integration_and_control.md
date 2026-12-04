# Shared Stage — Control, Integration & Physical Flow (All 4 Members)

**Scope**: Combine Subteam 1 + `systolic_array` + Subteam 2 with top-level control, verify full-system correctness, run LibreLane 3.0.14 (RTL-to-GDS + GLS), and write the submission document.
**Total SRAM Budget**: **6 KB** (`4 KB` image + `1 KB` kernel + `1 KB` output $\le 8\text{ KB}$ limit).

---

## Files & Responsibilities

| File | Responsibility |
|---|---|
| `rtl/controller.v` | Top-level job FSM (`IDLE`, `ACCEPT`, `LOAD_KERNEL`, `LOAD_IMAGE`, `RUN_PASS`, `DRAIN`, `DONE`). Samples `cfg_*` on `start && ready`, sequences $8 \times 8$ tile passes (`passes(0)`), coordinates SRAM read/write schedules and ping-pong half locks. No mid-pass stalls (Option B): before the first pass of output block `b`, waits until output SRAM half `b % 2` has been fully streamed out; `systolic_array.en` is tied to `1`. Relies on the self-timed 4-bit PE Director + 5-bit Multiplexer Director for a uniform `D2 = 18`-cycle drain starting at `Td = ml + 16`. Pulses `done` for **1 cycle** after the last output word transfers. |
| `rtl/conv_accel.v` | Top-level wrapper with the **exact fixed ports**. Connects `controller`, Subteam 1, `systolic_array`, and Subteam 2. Ensures `ready`, `done`, `in_ready`, `out_valid` are `0` during `rst_n == 0`. |
| `rtl/files.f` | Lists every `rtl/*.v` file in compile order, relative to repo root (do **not** list PDK SRAM models). |
| `config/lib/*.lib` | Fixed copies of all used SRAM `.lib` files (`max_transition = 0.5` on `addr0`, `addr1`, `wmask0`). |
| `config/config.json` | LibreLane 3.0.14 config with relative paths only (`dir::` and `pdk_dir::`), chosen `CLOCK_PERIOD`, macro declarations, and floorplan. |
| `final/` | Copy of `runs/<tag>/final/` from the clean submitted LibreLane run (`nl/conv_accel.nl.v`, `metrics.json`, GDS). |
| `docs/design.md` | Final design document: architecture + numbers, per-block synthesis FF counts, SRAM macros & total capacity (`6 KB <= 8 KB`), any check waivers, `.lib` slew extrapolation note, PPA numbers, and team contributions. |

---

## Full-System Verification & Flow Checklist

### 1. RTL Simulation (Public + Custom Edge Tests)
```bash
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"
CELLS="$PDK/libs.ref/sky130_fd_sc_hd/verilog"

# Compile and run all public tests
iverilog -g2005 -s tb_conv_accel -o sim.vvp -c rtl/files.f tb/tb_conv_accel.v $MACROS
for t in tests/public/*.in; do vvp -n sim.vvp +test=${t%.in}; done | grep -Ev " (Reading|Writing) "
python3 scripts/check.py tests/public
```
Generate extra stress tests with `model/gold.py` covering:
- Min/max sizes (`N=16,64`, `K=2,16`), `M=1..255`, `s=0..31`
- Heavy `--stall-in` and `--stall-out` + `--start-delay`
- Back-to-back jobs with different configs without reset (`data=max`, `data=ones`, `data=ramp`, `data=random`)

### 2. LibreLane 3.0.14 & Gate-Level Simulation (GLS)
- Clean DRC (Magic & KLayout), LVS, antenna, XOR, and typical-corner timing (`nom_tt_025C_1v80`).
- Run GLS on `final/nl/conv_accel.nl.v`:
```bash
iverilog -g2012 -DFUNCTIONAL -DUNIT_DELAY=#1 -s tb_conv_accel -o gls.vvp \
  tb/tb_conv_accel.v final/nl/conv_accel.nl.v \
  $CELLS/primitives.v $CELLS/sky130_fd_sc_hd.v $MACROS
for t in tests/public/*.in; do vvp -n gls.vvp +test=${t%.in}; done | grep -Ev " (Reading|Writing) "
python3 scripts/check.py tests/public
```
- Optional Bonus (+3): Overlapped jobs (`ready` raised early) after base design passes all tests with a clean flow.
