# 05 — Input Side & Controller (`rtl/input_side.v`, `rtl/controller.v`)

- **Role**: Manages `start`/`ready`/`done`, `in_valid`/`in_ready`, tile/pass counters, and SRAM read/write schedules.
- **Status**: Planned

## Job Lifecycle
1. `IDLE`: `ready = 1`, waits for `start == 1`.
2. `ACCEPT`: Samples `cfg_image_size`, `cfg_kernel_size`, `cfg_scale`, `cfg_shift`.
3. `LOAD_KERNEL`: Receives $\lceil K^2/4 \rceil$ 32-bit words.
4. `LOAD_IMAGE`: Receives $\lceil N^2/4 \rceil$ 32-bit words.
5. `RUN_PASS` / `DRAIN`: Executes $8 \times 8$ output tiles (`passes(0)`), overlapping drain via `director`.
6. `DONE`: Pulses `done = 1` for **exactly 1 cycle** after the last output word is transferred, then returns to `IDLE` without reset.
