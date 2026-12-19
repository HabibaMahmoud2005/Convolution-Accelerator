# Team PnR Tuning Log (`conv_accel`)

Shared tracker for all LibreLane tuning runs. After each run, log & push with:

```bash
make log-run NOTE="short note"
git add results/tuning_log.md && git commit -m "tune: log run" && git push
```

| Status | Run Tag | Logged | Who | Mode | Config Knobs | `T_eff` (ns) | `ws_ss` (ns) | PPA Area (mm²) | Power (mW) | `p6` Time (ms) | `p6` Energy (µJ) | Signoff (`M-DRC`/`K-DRC`/`LVS`/`Ant`/`XOR`/`S`/`H`) | HoldBufs | Note |
| :---: | :--- | :---: | :--- | :---: | :--- | ---: | ---: | ---: | ---: | ---: | ---: | :---: | ---: | :--- |
| FAIL ❌ | `RUN_2026-12-18_20-47-32` | `12-18 21:41` | Ali | BASE | `CLK=24, AREA 0, H=0.1/0.05, PGRT=F` | `14.916` | `+0.27` | `1.6333` | `35.49` | **`0.3020`** | **`10.718`** | `1318/0/0/0/0/0/0` | `9016` | pre-maglef Magic DRC fix |
