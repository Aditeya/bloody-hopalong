# Project facts

This is the `bloody_hopalong` Blood package: a Blood remake of Hopalong Visoxide.
It has a parallel CPU rasterizer and a Metal GPU post pass for macOS.

## Commands

- `blood check` and `blood test` after edits (106 tests).
- `blood build` writes `./bloody_hopalong`.
- `./bloody_hopalong --bench` runs the benchmark (percentiles, CPU band sweep, GPU particle sweep to 5M).
- Deterministic headless run: `./bloody_hopalong --cpu --seed 42 --steps 5 --dt 0.016 --headless-render out.png`.
- Scripted headless run: `BLOOD_UI_HEADLESS_SCRIPT=1 ./bloody_hopalong --headless-render out.png`.
- `--gpu` and `--cpu` force the render path. On macOS with Metal, GPU mode is the default.

## Source map

- `main.blood`: CLI dispatch (`parse_args` lives in `app.blood`).
- `sim.blood`: Hopalong math, `HopalongSim`, settings, orbit history, and shared `baked_orbits` snapshots.
- `render.blood`: view-projection uniforms and the shared tone curve constants with `raster.blood`.
- `raster.blood`: chunked projection (512 particles), band buckets, u16 linear accumulation, 64K tone-map LUT, 3x3 at 720p / 5x5 at 1440p splats.
- `sprite.blood`: `Sprite`, luminance sampling, and `kernel_weights` / `kernel9`.
- `gpu.blood`: `GpuParticles` extern service, shared snapshot upload slots, `pack_gpu_meta_with`, GPU sprite filter.
- `ffi/gpu_mac.m`: Metal post pass. Point primitives (one vertex per particle), adaptive RGBA16F accumulation (full up to 2M, half above 2M, quarter above 4M), composite tone map, prewarm, 4-slot metadata ring, shared panel/pill masks. The `blood_mac_set_post_pass` ABI is pinned to Blood 0.0.19 `pkg/ui/mac/ui_abi.h`.
- `ffi/gpu_stub.c`: non-Mac GPU stubs (`available` and `prewarm` return 0, `frame` returns 0).
- `preset.blood`: `hopalong-preset v1` text format, validation, clamping, and `apply_preset`.
- `bench.blood`: `--bench`; uses `AppState.with_seed` and `frame_once`.

## Package and platform

- Package caps: `.Fs`, `.Env`, `.Stdio`, `.Clock`, `.Random`, `.Scheduler` (same for `test_caps`).
- FFI symbols are listed in `package.blood`; add a symbol there for each new `extern service` op.
- `ui.WindowHost` tests need `provide { ui.WindowHost, std.sys.Clock.Live, std.tasks.PoolTasks, GpuParticles }`. Real-filesystem tests use `provide { std.sys.Host }`; memory filesystem tests use `provide { std.sys.MemFs }`.
- GPU tests check `gpu_available()` and return early on targets without Metal.
- Need `std.sys.Fs` in a signature to use the filesystem; `std.sys.Stdio` for `eprintln`.
- Tests that need tasks write `provide { std.tasks.PoolTasks }`.
- The embedded `galaxy_data.blood` must stay equal to `assets/galaxy.png`.
