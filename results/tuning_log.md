# Team PnR Tuning Log (`conv_accel`)

Shared tracker for all LibreLane tuning runs. After each run, log & push with:

```bash
make log-run NOTE="short note"
git add results/tuning_log.md && git commit -m "tune: log run" && git push
```

|   Status   | Run Tag                   |    Logged     | Who    | Mode | Config Knobs                                    | `T_eff` (ns) | `ws_ss` (ns) | PPA Area (mm²) | Power (mW) | `p6` Time (ms) | `p6` Energy (µJ) | Signoff (`M-DRC`/`K-DRC`/`LVS`/`Ant`/`XOR`/`S`/`H`) | HoldBufs | Note                                                                                               |
| :--------: | :------------------------ | :-----------: | :----- | :--: | :---------------------------------------------- | -----------: | -----------: | -------------: | ---------: | -------------: | ---------------: | :-------------------------------------------------: | -------: | :------------------------------------------------------------------------------------------------- |
|  FAIL ❌   | `RUN_2026-12-18_20-47-32` | `12-18 21:41` | Ali    | BASE | `CLK=24, AREA 0, H=0.1/0.05, PGRT=F`            |     `14.916` |      `+0.27` |       `1.6333` |    `35.49` |   **`0.3020`** |     **`10.718`** |                 `1318/0/0/0/0/0/0`                  |   `9016` | pre-maglef Magic DRC fix                                                                           |
| ABORTED ❌ | `clk20_margins`           | `12-19 13:59` | Habiba | BASE | `CLK=20, AREA 0, H=0.3/0.2, PGRT=T`             |          `—` |          `—` |            `—` |        `—` |            `—` |              `—` |                      `aborted`                      |      `—` | stopped at 45-openroad-globalrouting; PGRT=T, H=0.3/0.2: GRT-0116 congestion, 6399 hold bufs       |
| ABORTED ❌ | `RUN_2026-12-18_23-13-20` | `12-18 23:19` | Ali    | BASE | `CLK=24, AREA 0, H=0.1/0.05, PGRT=F`            |          `—` |          `—` |            `—` |        `—` |            `—` |              `—` |                      `aborted`                      |      `—` | stopped at 37-openroad-resizertimingpostcts                                                        |
| ABORTED ❌ | `RUN_2026-12-19_14-15-37` | `12-19 14:28` | Ali    | BASE | `CLK=21, AREA 2, H=0.15/0.1, PGRT=T, CTS_BAL=T` |          `—` |          `—` |            `—` |        `—` |            `—` |              `—` |                      `aborted`                      |      `—` | stopped at 43-openroad-resizertimingpostgrt; short note                                            |
| CLEAN ✅ | `RUN_2026-12-19_17-22-41` | `12-19 18:55` | Ali | BASE | `CLK=21, AREA 2, H=0.15/0.1, PGRT=F` | `13.667` | `-1.87` | `1.6269` | `38.72` | **`0.2767`** | **`10.714`** | `0/0/0/0/0/0/0` | `10185` | Best CLEAN Base so far (beats clk22 on Time, Energy & Area) |
| CLEAN ✅ | `clk22` | `12-19 17:47` | Habiba | BASE | `CLK=22, AREA 0, H=0.1/0.05, PGRT=T` | `13.881` | `-1.42` | `1.6343` | `38.45` | **`0.2810`** | **`10.806`** | `0/0/0/0/0/0/0` | `9017` | all LibreLane checkers pass; 13 ss setup warnings only |
| FAIL ❌ | `clk20` | `12-19 15:01` | Habiba | BASE | `CLK=20, AREA 0, H=0.1/0.05, PGRT=T` | `12.890` | `-2.22` | `1.6343` | `42.28` | **`0.2610`** | **`11.034`** | `0/0/0/4/0/0/8` | `9015` | PGRT=T. ss hold -0.09 (8 vio), antenna 2 pins+2 nets |
| FAIL ❌ | `clk17` | `12-19 03:53` | Habiba | BASE | `CLK=17, AREA 0, H=0.1/0.05, PGRT=F` | `11.442` | `-2.18` | `1.6333` | `50.07` | **`0.2317`** | **`11.599`** | `0/0/0/0/0/0/99` | `8998` | PGRT=F. ss hold -0.67 (99 vio), ss setup -2.18 |
