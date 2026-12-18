#!/usr/bin/env bash
# gen_tests.sh - writes the team's extra full-system tests into tests/mine (model/gold.py).
# Run from the repository root:  bash scripts/gen_tests.sh
# Then:                          bash scripts/run_tests.sh tests/mine
set -e
G="python3 model/gold.py make"
D=tests/mine

# --- sizes at the edges of the legal range -------------------------------------------------
$G $D/e01_s1_max      --job N=16,K=16,M=255,s=0,data=max     # S = 1: one pixel, saturates to 255
$G $D/e02_s1_s31      --job N=16,K=16,M=255,s=31,data=max    # 33-bit scaled value, s = 31 -> 2
$G $D/e03_n64_k2      --job N=64,K=2,M=37,s=9                # S = 63: 8x8 tiles, last 7 wide
$G $D/e04_n64_k16_max --job N=64,K=16,M=255,s=31,data=max    # largest acc (0xFE0100) and K
$G $D/e05_n16_k2      --job N=16,K=2,M=1,s=0,data=small      # S = 15, M = 1, s = 0 (no rounding)
$G $D/e06_s8_s9       --job N=23,K=16,M=200,s=20 --job N=24,K=16,M=200,s=20   # S = 8, S = 9 (1-wide tile)
$G $D/e07_n_mod4      --job N=61,K=5,M=90,s=15 --job N=62,K=6,M=91,s=15 --job N=63,K=7,M=92,s=16
$G $D/e08_short_passes --job N=18,K=2,M=50,s=6 --job N=19,K=2,M=51,s=6 --job N=20,K=2,M=52,s=6 \
                      --job N=21,K=2,M=53,s=6 --job N=18,K=3,M=54,s=7 --job N=19,K=3,M=55,s=7 \
                      --job N=17,K=2,M=9,s=3,data=max --job N=25,K=2,M=7,s=2   # narrow last tiles: tiny ml

# --- rounding and saturation -----------------------------------------------------------------
$G $D/r01_halves      --job N=16,K=2,M=1,s=1,data=ramp --job N=17,K=3,M=3,s=2,data=ramp \
                      --job N=18,K=2,M=1,s=2,data=ones                    # exact halves round up
$G $D/r02_all_shifts  $(for s in 0 1 2 7 8 15 16 23 24 30 31; do echo --job N=20,K=4,M=255,s=$s; done)
$G $D/r03_scales      $(for m in 1 2 127 128 254 255; do echo --job N=16,K=3,M=$m,s=12; done)
$G $D/r04_zero_ones   --job N=20,K=5,M=255,s=0,data=ones --job N=16,K=8,M=1,s=31,data=ones

# --- back pressure, input gaps, start delay ----------------------------------------------------
$G $D/s01_out_stall   --job N=64,K=2,M=77,s=10 --stall-out 90,40 --seed 3      # output halves fill up
$G $D/s02_in_stall    --job N=63,K=3,M=50,s=8 --stall-in 80,10 --seed 4        # long in_valid gaps
$G $D/s03_both        --job N=40,K=9,M=99,s=17 --job N=19,K=2,M=5,s=3 \
                      --stall-in 50,6 --stall-out 70,25 --start-delay 40 --seed 5
$G $D/s04_ready_1cyc  --job N=16,K=3,M=1,s=0 --job N=16,K=3,M=1,s=0 --stall-out 99,3 --seed 6

# --- back-to-back jobs without reset (different sizes, stale SRAM data) ------------------------
$G $D/b01_big_small   --job N=64,K=3,M=129,s=17 --job N=16,K=2,M=9,s=4 --job N=64,K=16,M=3,s=14 \
                      --job N=17,K=16,M=250,s=22 --job N=33,K=8,M=60,s=16
ARGS=""
for i in $(seq 0 23); do
  N=$(( 16 + (i * 37) % 49 )); K=$(( 2 + (i * 11) % 15 )); [ $K -gt $N ] && K=$N
  M=$(( 1 + (i * 97) % 255 )); S=$(( (i * 13) % 32 ))
  DATA=random; [ $((i % 6)) -eq 5 ] && DATA=max; [ $((i % 6)) -eq 4 ] && DATA=ramp
  ARGS="$ARGS --job N=$N,K=$K,M=$M,s=$S,data=$DATA,seed=$((100 + i))"
done
$G $D/b02_sweep24 $ARGS --stall-in 20,3 --stall-out 30,5 --start-delay 3 --seed 7

# --- every output size S = 1..63 (every last-block height 1..8: all row-aggregation cases) ----
ARGS=""
for S in $(seq 1 63); do
  if [ $S -le 15 ]; then K=$(( 17 - S )); else K=$(( 2 + S % 7 )); [ $(( S + K - 1 )) -gt 64 ] && K=$(( 65 - S )); fi
  N=$(( S + K - 1 ))
  DATA=random; [ $((S % 8)) -eq 7 ] && DATA=max
  ARGS="$ARGS --job N=$N,K=$K,M=$(( 1 + (S * 41) % 255 )),s=$(( (S * 7) % 32 )),data=$DATA,seed=$((300 + S))"
done
$G $D/b03_all_sizes $ARGS --stall-out 10,4 --seed 8
