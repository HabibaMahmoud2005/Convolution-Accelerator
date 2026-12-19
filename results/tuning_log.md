# Team PnR Tuning Log (`conv_accel`)

Shared tracker for all LibreLane tuning runs. After each run, log & push with:

```bash
make log-run NOTE="short note"
git add results/tuning_log.md && git commit -m "tune: log run" && git push
```

| Status | Run Tag | Logged | Who | Mode | Config Knobs | `T_eff` (ns) | `ws_ss` (ns) | PPA Area (mm²) | Power (mW) | `p6` Time (ms) | `p6` Energy (µJ) | Signoff (`M-DRC`/`K-DRC`/`LVS`/`Ant`/`XOR`/`S`/`H`) | HoldBufs | Note |
| :---: | :--- | :---: | :--- | :---: | :--- | ---: | ---: | ---: | ---: | ---: | ---: | :---: | ---: | :--- |
| FAIL ❌ | `RUN_2026-12-18_20-47-32` | `12-18 21:41` | Ali | BASE | `CLK=24, AREA 0, H=0.1/0.05, PGRT=F` | `14.916` | `+0.27` | `1.6333` | `35.49` | **`0.3020`** | **`10.718`** | `1318/0/0/0/0/0/0` | `9016` | pre-maglef Magic DRC fix |
| FAIL ❌ | `clk17` | `12-19 03:53` | Habiba | BASE | `CLK=17, AREA 0, H=0.1/0.05, PGRT=F` | `11.442` | `-2.18` | `1.6333` | `50.07` | **`0.2317`** | **`11.599`** | `0/0/0/0/0/980/99` | `8998` | PGRT=F. hold -0.67 ss, setup -2.18 ss (980 vio), DRC/LVS/antenna clean |
| FAIL ❌ | `clk20` | `12-19 15:01` | Habiba | BASE | `CLK=20, AREA 0, H=0.1/0.05, PGRT=T` | `12.890` | `-2.22` | `1.6343` | `42.28` | **`0.2610`** | **`11.034`** | `0/0/0/4/0/58/8` | `9015` | PGRT=T default margins. ss hold -0.09 (8 vio), ss setup -2.22 (58 vio), antenna 2 pins+2 nets FAIL |
| ABORTED ❌ | `clk20_margins` | `12-19 13:59` | Habiba | BASE | `CLK=20, AREA 0, H=0.3/0.2, PGRT=T` | `—` | `—` | `—` | `—` | `—` | `—` | `aborted` | `—` | stopped at 45-openroad-globalrouting; PGRT=T, H=0.3/0.2: GRT-0116 congestion, 6399 hold bufs |
| FAIL ❌ | `t1_clk15` | `12-19 18:13` | Mariam | BASE | `CLK=15, AREA 2, H=0.1/0.05, PGRT=T, CTS_BAL=T, ASV=T, FO=10, UTIL=50` | `10.672` | `-2.46` | `1.6215` | `60.15` | **`0.2161`** | **`12.999`** | `0/0/0/0/0/0/276` | `9482` | scaler isolation removed, CLK=15, ASV=T; ss hold fails on input ports only |
| CLEAN ✅ | `t2_clk15` | `12-19 20:02` | Mariam | BASE | `CLK=15, AREA 2, H=0.1/0.05, PGRT=T, CTS_BAL=T, ASV=T, FO=10, UTIL=50` | `10.305` | `-1.68` | `1.6271` | `49.67` | **`0.2087`** | **`10.364`** | `0/0/0/0/0/0/0` | `9326` | + mux register, registered kernel_gate req, input hold_delay cells; resumed from step 56 after STA hang |
