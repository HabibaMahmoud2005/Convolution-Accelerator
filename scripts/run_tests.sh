#!/usr/bin/env bash
# run_tests.sh - Compiles RTL with tb_conv_accel + tb_top_monitor using Icarus Verilog 12.0,
# runs every test in the given folders (default: tests/public tests/mine), and checks outputs.
#
# Usage:
#   bash scripts/run_tests.sh [--overlapped] [folder ...]
set -e

OVERLAPPED=0
if [ "$1" = "--overlapped" ]; then
  OVERLAPPED=1
  shift
fi

IVERILOG="/usr/bin/iverilog"
VVP="/usr/bin/vvp"
[ -x "$IVERILOG" ] || IVERILOG="iverilog"
[ -x "$VVP" ]      || VVP="vvp"

FILELIST="rtl/files.f"
[ "$OVERLAPPED" -eq 1 ] && FILELIST="rtl/files_overlapped.f"

PDK=${PDK:-$(ls -d ~/.ciel/ciel/sky130/versions/*/sky130A | head -1)}
MACROS="$PDK/libs.ref/sky130_sram_macros/verilog/*.v"
DIRS=${@:-tests/public tests/mine}

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT
SIM="$TMPDIR/sim.vvp"
LOG="$TMPDIR/mon.log"

"$IVERILOG" -g2005 -s tb_conv_accel -s tb_top_monitor -o "$SIM" -c "$FILELIST" \
            tb/tb_conv_accel.v tb/tb_top_monitor.v $MACROS

for d in $DIRS; do
  for t in "$d"/*.in; do
    "$VVP" -n "$SIM" +test="${t%.in}" | grep -Ev " (Reading|Writing) |\\\$finish|\\[MON\\] job" | tee -a "$LOG"
  done
done

MON=$(grep -c "\[MON\] ERROR" "$LOG" || true)
echo "protocol monitor errors: $MON"
python3 scripts/check.py $DIRS
[ "$MON" -eq 0 ]
