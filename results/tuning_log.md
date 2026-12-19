# Team PnR Tuning Log (`conv_accel`)

Shared tracker for all LibreLane tuning runs. After each run, log & push with:

```bash
make log-run NOTE="short note"
git add results/tuning_log.md && git commit -m "tune: log run" && git push
```

| Status | Run Tag | Logged | Who | Mode | Config Knobs | `T_eff` (ns) | `ws_ss` (ns) | PPA Area (mm²) | Power (mW) | `p6` Time (ms) | `p6` Energy (µJ) | Signoff (`M-DRC`/`K-DRC`/`LVS`/`Ant`/`XOR`/`S`/`H`) | HoldBufs | Note |
| :---: | :--- | :---: | :--- | :---: | :--- | ---: | ---: | ---: | ---: | ---: | ---: | :---: | ---: | :--- |
| FAIL ❌ | `RUN_2026-12-18_20-47-32` | `12-18 21:41` | Ali | BASE | `CLK=24, AREA 0, H=0.1/0.05, PGRT=F` | `14.916` | `+0.27` | `1.6333` | `35.49` | **`0.3020`** | **`10.718`** | `1318/0/0/0/0/0/0` | `9016` | pre-maglef Magic DRC fix |
| ABORTED ❌ | `RUN_2026-12-18_23-13-20` | `12-18 23:19` | Ali | BASE | `CLK=24, AREA 0, H=0.1/0.05, PGRT=F` | `—` | `—` | `—` | `—` | `—` | `—` | `aborted` | `—` | stopped at 37-openroad-resizertimingpostcts |
| ABORTED ❌ | `RUN_2026-12-19_14-15-37` | `12-19 14:28` | Ali | BASE | `CLK=21, AREA 2, H=0.15/0.1, PGRT=T, CTS_BAL=T` | `—` | `—` | `—` | `—` | `—` | `—` | `aborted` | `—` | stopped at 43-openroad-resizertimingpostgrt; short note |
