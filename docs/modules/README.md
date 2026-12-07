# Hardware Modules & Verification Index

| #   | Module                  | RTL File                               | Status               | Doc                                                      |
| --- | ----------------------- | -------------------------------------- | -------------------- | -------------------------------------------------------- |
| 1   | Processing Element (PE) | `rtl/pe.v`                             | Implemented & Tested | [01_pe.md](01_pe.md)                                     |
| 2   | Systolic Array (8×8)    | `rtl/systolic_array.v`                 | Implemented & Tested | [02_systolic_array.md](02_systolic_array.md)             |
| 3   | Output Stage            | `rtl/output_stage.v`                   | Implemented & Tested | [03_output_stage.md](03_output_stage.md)                 |
| 4   | Memory Subsystem        | `rtl/mem_subsys.v`                     | Planned              | [04_memory_subsys.md](04_memory_subsys.md)               |
| 5   | Controller & Top Level  | `rtl/controller.v`, `rtl/conv_accel.v` | Implemented & Tested | [05_input_and_controller.md](05_input_and_controller.md) |

---

## Full-System Simulation & Grading Commands

_(Run from the repository root after all modules are integrated into `rtl/conv_accel.v` and listed in `rtl/files.f`.)_

```bash
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"
CELLS="$PDK/libs.ref/sky130_fd_sc_hd/verilog"
```

### RTL Simulation

```bash
iverilog -g2005 -s tb_conv_accel -o sim.vvp -c rtl/files.f tb/tb_conv_accel.v $MACROS
for t in tests/public/*.in; do vvp -n sim.vvp +test=${t%.in}; done | grep -Ev " (Reading|Writing) "
python3 scripts/check.py tests/public
```

### Team Tests (public + `tests/mine`, with the protocol monitor)

```bash
bash scripts/gen_tests.sh   # (re)writes tests/mine with model/gold.py
bash scripts/run_tests.sh   # runs tests/public and tests/mine; fails on any mismatch or monitor error
```

### Generate Custom Tests

```bash
python3 model/gold.py make tests/mine/t1 --job N=20,K=5,M=77,s=9 --job N=16,K=2,M=1,s=0
python3 model/gold.py make tests/mine/t2 --job N=24,K=7,M=200,s=14,data=ramp --stall-in 30,4 --stall-out 50,8 --seed 5
```

### Gate-Level Simulation (After LibreLane 3.0.14)

```bash
iverilog -g2012 -DFUNCTIONAL -DUNIT_DELAY=#1 -s tb_conv_accel -o gls.vvp \
  tb/tb_conv_accel.v final/nl/conv_accel.nl.v \
  $CELLS/primitives.v $CELLS/sky130_fd_sc_hd.v $MACROS
for t in tests/public/*.in; do vvp -n gls.vvp +test=${t%.in}; done | grep -Ev " (Reading|Writing) "
python3 scripts/check.py tests/public
```
