# 04 — Memory Subsystem (`rtl/mem_subsys.v`)

- **Role**: Wraps PDK `sky130_sram_macros` ($\le 8\text{ KB}$ total capacity) for bulk image/kernel/output storage.
- **Status**: Planned

## Constraints & `.lib` Fix
- **No flip-flop buffers** for bulk data.
- **2-cycle SRAM read latency**: request at cycle `t`, data lands at `t+1`, visible to PE col 0 at `t+2`.
- **Required `.lib` fix**: Copy used SRAM `.lib` files into `config/lib/` and change `max_transition` on `addr0`, `addr1`, `wmask0` from `0.04` to `0.5` to avoid LibreLane `RSZ-0090`.

## Planned Test (`tb/tb_mem_subsys.v`)
```bash
PDK=$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"
iverilog -g2005 -s tb_mem_subsys -o tb_mem.vvp rtl/mem_subsys.v tb/tb_mem_subsys.v $MACROS
vvp -n tb_mem.vvp | grep -Ev " (Reading|Writing) "
rm -f tb_mem.vvp
```
