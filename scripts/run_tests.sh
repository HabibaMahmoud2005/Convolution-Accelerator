#!/usr/bin/env bash
# run_tests.sh - compiles rtl/files.f with tb/tb_conv_accel.v and the protocol monitor
# tb/tb_top_monitor.v, runs every test of the given folders (default: tests/public tests/mine)
# and checks the outputs with scripts/check.py. Fails if the monitor reports any error.
# Run from the repository root:  bash scripts/run_tests.sh [folder ...]
set -e
PDK=${PDK:-$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)}
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"
DIRS=${@:-tests/public tests/mine}
SIM=$(mktemp -d)/sim.vvp

LOG=$(mktemp)
iverilog -g2005 -s tb_conv_accel -s tb_top_monitor -o "$SIM" -c rtl/files.f \
         tb/tb_conv_accel.v tb/tb_top_monitor.v $MACROS
for d in $DIRS; do
  for t in "$d"/*.in; do
    vvp -n "$SIM" +test="${t%.in}" | grep -Ev " (Reading|Writing) |\\\$finish|\\[MON\\] job" | tee -a "$LOG"
  done
done
rm -f "$SIM"
MON=$(grep -c "\[MON\] ERROR" "$LOG" || true); rm -f "$LOG"
echo "protocol monitor errors: $MON"
python3 scripts/check.py $DIRS
[ "$MON" -eq 0 ]
