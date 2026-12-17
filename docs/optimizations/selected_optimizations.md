# Selected Optimizations

## ✓ Do First — Stage 2 (high gain, low risk)

1. **Overlapped Pass Start (`director = 10011`)**
   - Files: `rtl/mux_director.v`, `rtl/output_stage.v`, `rtl/controller.v`, `rtl/conv_accel.v`
2. **Early Phase 3 (compute on Unit 0 while Unit 1 loads)**
   - Files: `rtl/input_loader.v`, `rtl/controller.v`, `rtl/conv_accel.v`
3. **Remove the 4-cycle FSM bubble between passes**
   - Files: `rtl/controller.v`, `rtl/image_reader.v`, `rtl/kernel_feeder.v`
4. **Fix Scaler + Input Loader timing (instant 24 → ~19.5 ns clock!)**
   - Files: `rtl/scaler.v`, `rtl/controller.v`, `rtl/output_stage.v`, `rtl/input_loader.v`, `rtl/conv_accel.v`
5. **Turn off idle SRAM ports (`csb`) + mute idle PE multipliers**
   - Files: `rtl/image_sram.v`, `rtl/kernel_sram.v`, `rtl/output_sram.v`, `rtl/pe.v`

## ★ Do Next — Stage 2b (medium effort, big gain)

6. **Row Aggregation (flat bottom rows)**
   - Files: `rtl/controller.v`, `rtl/image_reader.v`, `rtl/conv_accel.v`
7. **Multi-Job Overlap (4-quarter kernel + reuse Unit 0 after 4 block rows)**
   - Files: `rtl/controller.v`, `rtl/input_loader.v`, `rtl/kernel_sram.v`, `rtl/kernel_feeder.v`, `rtl/image_sram.v`, `rtl/image_reader.v`, `rtl/conv_accel.v`

## ♦ Stage 3 — Code Optimization

9. **Custom half/full-adder multiplier tree + carry-save MAC (or PE pipelining) + clock gating**
   - Files: `rtl/pe.v`, `rtl/scaler.v`, `rtl/systolic_array.v` *(+ `rtl/controller.v` if PE pipelining adds 1 cycle)*
