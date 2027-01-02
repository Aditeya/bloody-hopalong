# bloody_hopalong

Blood package: Hopalong orbit visualizer with a portable CPU rasterizer and a macOS Metal GPU pass. `README.md` holds user behavior, flags, presets, and controls. `docs/performance.md` holds recorded measurements and parity results. Update the matching document when behavior changes.

## Work loop

1. Change code and tests together. A feature, control, preset, or performance change also updates `README.md` and `docs/performance.md`.
2. Run `blood check` and `blood test`. Both must pass with zero failures and zero refusals.
3. Run `blood build` and exercise the changed path: `./bloody_hopalong --cpu --seed 42 --steps 5 --dt 0.016 --headless-render out.png`, a scripted headless GPU run, or `./bloody_hopalong --bench`.
4. Done means the test output and one artifact are visible: pixel hash, benchmark row, screenshot, or issue list.

## Routing: open the file when the task touches it

- CPU splats, bands, tone map -> `raster.blood` and `sprite.blood`. Keep CPU splat radius, exposure, fog, and the `c / (1 + c)` curve aligned with the Metal shader. Projection chunks group their visible splats into per-band slices in the slot header; band workers read only their own slice. Square 3x3, 5x5, and 7x7 kernels (720p, 1440p, 4K buffer heights) use 16-lane u16 SIMD row adds over rows padded by 32 u16 lanes (`row_stride = rw*3 + 32`); other radii/shapes use the scalar loop. Keep `@overflow(wrap)` on `Rasterizer.render`, keep saturation inline (`min<u32>`, not `std.u16.saturating_add`, which is an out-of-line call), and keep the SIMD/scalar tests bit-exact at 1280x720, 2560x1440, and 3840x2160. `Rasterizer.scalar_rows` is the test seam that forces the scalar loop.
- Metal pass, masks, point size, accumulation resolution -> `ffi/gpu_mac.m` and `gpu.blood`. Accumulation is full resolution through 2M particles, half above 2M, and quarter above 4M. Host precomputes `uv_rect` and `limits` uniforms for the fragment shader; `VOut` carries only clip position, point size, and tint. `fast_distance_sq` in `gpu.blood` mirrors the shader's bit-hack + two-Newton distance; keep the magic constant and both Newton lines in sync with `vs_main`. Stage-boundary timestamp counters (`set_counters`, `counter_ns`) are enabled only for the bench stage profile and return 0 on unsupported targets/stubs.
- Orbit math, history, palette, look, camera, snapshots -> `sim.blood`. Orbit shape depends only on parameters `a..e`, formula, subset count, and point count (`generate_orbit_fixed`). `install_baked` recycles empty snapshot slots. A set that passes the camera returns to `wrap_spawn_z(level_count)` and fades in with `wrap_fade` over `wrap_fade_dist` (at most 900 units and at most half the travel to the camera plane). Both renderers must apply this same fade: CPU multiplies the fog factor by it, GPU stores it in metadata alpha (pack_gpu_meta / pack_gpu_meta_with) and the vertex shader multiplies fog by `md.color.a` before the visibility cull. Keep `wrap_fade` a pure function of position for deterministic replays.
- Settings window pages, controls, shortcuts, event loop, CLI parsing, theme mode -> `app.blood`. CLI entry is `main.blood`. Preset text and file I/O live in `preset.blood`. Benchmark lives in `bench.blood`. The app display name is `APP_NAME` ("Bloody Hopalong") in `theme.blood`; the window title and macOS menu bar use it, and `apply_app_name()` renames the first main-menu item and Hide/Quit labels.
- AppKit menu tracking and live resize run a nested event loop in `NSEventTrackingRunLoopMode`, blocking the main Blood loop inside poll. `hopalong_live_watch` (FFI, `ffi/theme_mac.m`) owns an `NSTimer` registered only for that mode; its callback `hopalong_live_frame` takes the parked `RunState` from `std.hot.box` and calls `RunState.advance()`. Exported `@c_fn` callbacks may only need extern services (`ui.WindowHost`, `ThemeProbe`, `GpuParticles`), so `advance` uses `std.perf.now_ns()` and `step_frame_live`, which renders CPU frames with `Rasterizer.render_serial`. Keep `render_serial` bit-exact with `Rasterizer.render` (`raster_tests.blood`); the timer is active only around poll and routes the current content size when a live resize changes the viewport.
- Settings window look, cards, sliders, switches, segmented pickers, buttons, chips -> `hex_ui.blood`. Palette roles -> `theme.blood`. Keep controls monochrome (no colored accents). The window has seven sidebar pages (`Page`); `--page NAME` opens the panel on one page for captures. Frame stepping uses `scene.step_host`; `OutlineText` measures fixed 8 pt per byte and truncates proportional labels.
- macOS app identity -> `scripts/build-app.sh` builds `Bloody Hopalong.app` (bundle id `com.aditeya.bloodyhopalong`, `CFBundleIconFile` `AppIcon`, version from `APP_VERSION`). A bare `./bloody_hopalong` executable gets the generic exec icon in the Command-Tab switcher even after `setApplicationIconImage:`; only a real app bundle fixes the app switcher and Mission Control icon. Keep the bundle name equal to `APP_NAME` in `theme.blood`, the icon file copied from `assets/icon.icns`, and the bundle metadata matching `theme_tests.blood`. Keep `Bloody Hopalong.app` out of git (`.gitignore`).
- FFI service changes -> add every symbol in `package.blood` and keep the same signature in `ffi/gpu_stub.c` or the platform stubs. The `@c_fn` callback symbol `hopalong_live_frame` is anchored by `LiveFrameSym`; keep that reference in `run` or the linker drops the callback. `ffi/theme_mac.m` resolves the callback with `dlsym` so test binaries that link the FFI without `main` still link. Stub compile check: `clang -std=c11 -Wall -Wextra -Werror -fsyntax-only ffi/gpu_stub.c ffi/theme_linux.c ffi/theme_windows.c`. The post-pass ABI is pinned to Blood 0.0.19 `pkg/ui/mac/ui_abi.h`.
- Preset changes -> keep the `hopalong-preset v1` header for compatible keys. Old v1 files without `theme_mode` pin `theme`. Keep `APP_VERSION` equal to the `version` in `package.blood`.
- Platform work -> macOS is the tested runtime. Linux and Windows stubs compile-check, and their runtime checks are tracked in GitHub issues.

## Test patterns

- Headless UI or GPU test root: `provide { ui.WindowHost, std.sys.Clock.Live, std.tasks.PoolTasks, GpuParticles }`. Gate GPU tests with `if !gpu_available() { return }`.
- CPU raster tests: `provide { std.tasks.PoolTasks }`.
- Real filesystem read: `provide { std.sys.Host }`. In-memory read or write: `provide { std.sys.MemFs }`.
- Test titles with spaces can refuse substring filters. Pass the file (`blood test 'app_tests.blood'`) or the full title.
- `dbg()` is stripped in release builds. Assert the value or write a PPM/PNG to inspect.
- The golden raster pixel hash in `raster_tests.blood` changes only with an intended rendering change. Update it in the same commit.

## Invariants tests guard

- `galaxy_data.blood` equals `assets/galaxy.png`, and `icon_data.blood` equals `assets/icon.png`.
- Presets round-trip settings, orbit, hues, theme mode, and GPU mode. Shared presets reproduce the same points and colors across seeds.
- CPU and GPU agree on fog ratio, brightness, and full-frame parity (`app_tests.blood`).
- Long simulated time keeps the snapshot pool and history bounded (`sim_tests.blood`).
- The 3x3, 5x5, and 7x7 SIMD row paths match the scalar splat path pixel for pixel at 1280x720, 2560x1440, and 3840x2160 (`raster_tests.blood`).
- The single-threaded `render_serial` path matches the parallel banded renderer pixel for pixel at 640x360, 1280x720, and sparse 3840x2160 (`raster_tests.blood`).
- Wrap fade is zero at the spawn plane and rises monotonically to one before the camera; wrapped sets spawn with fade near zero and render brightness ramps from zero (`sim_tests.blood`, `raster_tests.blood`). The raster golden hash includes the fade.
- `fast_distance_sq` stays within 5e-6 relative error of sqrt over distances 1e-3..1e4, its fog error stays within the tested bounds, and the shader source holds the same constant and two Newton steps (`gpu_tests.blood`).
- GPU metadata carries linear light times exposure and the wrap fade in alpha, and the vertex shader fog uses the two-Newton fast distance; CPU/GPU parity stays within the test thresholds (`app_tests.blood`, `docs/performance.md`).
- Settings pages switch by sidebar click and toggle rows flip by pointer click and `Activate`, and the panel geometry matches `panel_rect` (`app_tests.blood`).
- Recorded benchmark numbers come from a clean `./bloody_hopalong --bench` run: `present` p50 near its ~1.2 ms minimum. A stalled host prints a warning; rerun on an idle host.
