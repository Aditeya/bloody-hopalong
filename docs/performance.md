# Performance

## Scope and setup

- Target: one app frame at 1280×720 points on a 2× display. That is 2560×1440 device pixels and 14,745,600 bytes per RGBA8 frame.
- Default scene: 196,000 particles (7 levels × 7 subsets × 4000 points).
- Machine: Apple M1 Pro (8 performance cores and 2 efficiency cores, 10 workers), macOS 27.2.1, Blood 0.0.19 release build, headless Metal host.
- Code commit: `5fd09b6`.
- Command: `blood build && ./bloody_hopalong --bench`.
- Samples: 101 warmed frames for the main sections, 31 samples for each GPU sweep point and CPU band count.
- Reference: 13.4 ms per frame (240 frames in 3.2 s, headless scripted run, before the parallel renderer).

## Recorded run

Times are in microseconds.

| Stage | p50 | p95 | p99 | Minimum |
|-------|-----|-----|-----|---------|
| CPU render (project + splat, 196k) | 4721 | 6708 | 8057 | 3950 |
| CPU clear + tone map (0 particles) | 1288 | 1794 | 2353 | 1226 |
| CPU upload (`replace_image`) | 1005 | 1367 | 1564 | 923 |
| CPU present (UI frame) | 1193 | 1569 | 1890 | 1124 |
| CPU full frame (196k) | 7989 | 10748 | 11731 | 7040 |
| CPU floor frame (0 particles) | 4248 | 5025 | 5112 | 3936 |
| GPU send (pack + upload) | 0 | 1 | 1 | 0 |
| GPU full frame (196k) | 1378 | 1639 | 1930 | 1317 |

- Same-run CPU baseline: full frame p50 = 7989 µs (1.68× faster than the 13.4 ms reference).
- The 196k GPU frame is 5.80× faster than the same-run CPU full frame (7989 µs / 1378 µs).
- Write bandwidth: 33.6 GB/s for a 64 MiB fill with 16-byte stores on all workers.
- Host condition check: `present` p50 = 1193 µs, close to its 1124 µs minimum, so this run is clean.

### CPU band sweep

Render only, 196,000 particles, 31 samples:

| Band count | p50 (µs) | p95 (µs) |
|------------|----------|----------|
| 10 | 5661 | 7453 |
| 20 | 4564 | 5359 |
| 40 | 4472 | 6024 |

The default band count is two bands for each worker (20 bands on 10 workers).

### GPU particle sweep

Full frame (send + scene step + present), 31 samples. `gpu-pass` is the last frame's command-buffer time from `MTLCommandBuffer.GPUEndTime - GPUStartTime`.

| Particles | Sets × points | p50 (µs) | p95 (µs) | p99 (µs) | GPU pass (µs, last frame) |
|-----------|---------------|----------|----------|----------|---------------------------|
| 196,000 | 7 × 7 × 4,000 | 1343 | 1469 | 1475 | 1053 |
| 490,000 | 7 × 7 × 10,000 | 2261 | 2611 | 2701 | 1941 |
| 980,000 | 7 × 7 × 20,000 | 4143 | 4462 | 4465 | 3800 |
| 2,450,000 | 7 × 7 × 50,000 | 5729 | 5988 | 6051 | 5450 |
| 5,000,000 (UI maximum) | 10 × 10 × 50,000 | 7054 | 7358 | 7464 | 6467 |

Both the 2.45M and 5M frames have p95 below the 16.7 ms period of a 60 Hz display (6.0 ms and 7.4 ms).

### Long-run memory stability

The simulation recycles empty snapshot slots in `install_baked`, so the snapshot pool stays bounded over long runs. The test `long simulated time keeps snapshot pool and history bounded` simulates 3000 steps of 50 ms (150 s, more than 100 orbit changes): the snapshot pool stays at 16 slots or fewer, history stays within 8 entries, and all sets keep valid live snapshots. The same test would see 152 slots without recycling.

The CPU renderer uses only portable Blood code: `std.tasks` worker chunks and `std.simd` stores, with no architecture-specific intrinsics.

A real wall-clock soak ran the windowed app (`./bloody_hopalong --seed 42`, default Metal GPU path) for 30 minutes on the M1 Pro, sampling RSS every 15 s (121 samples):

| Window | Median RSS |
|--------|------------|
| 2–10 min | 75.6 MB |
| 10–20 min | 75.3 MB |
| 20–30 min | 74.2 MB |
| Last 5 min | 74.2 MB |

- RSS stayed between about 72 and 78 MB after startup; the fitted slope after the first minute is −0.09 MB/min.
- The largest 30 s rise was a 4.2 MB transient; it returned to the plateau before the next sample.
- The process ran for 1805 s and ended with SIGTERM from the timer (`exit=143`), with no errors in its log.

## Changes that gave the speedup

1. Projection phase: workers project fixed 512-particle chunks into compact splat records.
2. Band buckets: a counting pass records the bands each splat touches. A prefix sum gives each projection chunk a disjoint slice in each band. Band workers read only their own splats and do not scan every record in every band.
3. Band count: the renderer derives the band count from the worker count (two bands for each worker) and accepts a benchmark override.
4. Clear and tone map: each band clears its chunk with 16-byte SIMD zero stores. It adds splats into a u16 fixed-point linear buffer. Then it maps each channel through a 64K tone-map lookup table to sRGB. The lookup table replaces one `pow` call for each channel for each pixel.
5. Resolution-independent splats: the splat radius comes from the frame height (3×3 at 720p, 5×5 at 1440p), the particle size multiplier, and the width on ultrawide frames. The kernel uses 8-bit fractional weights.
6. Shared snapshots: particle sets hold a snapshot slot and subset index. A wrap changes the slot and copies no point storage. Empty snapshot slots are recycled so long runs stay bounded. The GPU uploads each `(snapshot version, subset)` array one time and points metadata at its offset.
7. GPU accumulation: the particle pass accumulates linear light into an RGBA16F offscreen texture with additive blending. A composite pass applies the shared tone curve `c / (1 + c)` into the sRGB target. The accumulation texture uses half resolution above 2M particles and quarter resolution above 4M particles; the composite pass upsamples it with the linear sampler and the mask uses `scale / factor`.
8. GPU draws: the renderer draws one point primitive for each particle for each set. The vertex shader sets the point size, converts sRGB color and fog once for each vertex, and culls behind-camera and faint particles. This cuts vertex count and vertex output by 4× compared with the old four-vertex billboards.
9. GPU setup: the shader library and both pipelines compile during `prewarm`, before the first visible frame. Metadata uses a four-slot buffer ring.
10. CPU allocation: pixel, splat, bucket, and accumulation buffers use bulk allocation (`Vec.zeroed_u8`, `Vec.filled`) instead of one push for each element.
11. UI scene reuse: the loop presents the same scene while only the frame texture changes. The FPS text refreshes at 2 Hz, the orbit countdown from the panel refreshes at 4 Hz, and frame pacing uses an absolute 60 Hz deadline.

## Why a 1000× gain is not possible

The 1000× target is 13.4 µs per frame, or about 74,600 frames per second.

- Memory write bound: one 14.7 MB frame in 13.4 µs needs 1100 GB/s. Measured byte-store bandwidth is 33.6 GB/s in the recorded run. This count covers one write of the frame only. The upload and the present add more memory traffic.
- Per particle bound: 13.4 µs / 196,000 particles = 68 ps per particle. At 3.5 GHz, that is 0.24 cycles per particle. To read only the 8-byte orbit points (1.57 MB) in 13.4 µs needs 117 GB/s.
- Per pixel bound: 3.69M pixels in 13.4 µs = 275 pixels per nanosecond.
- Measured pipeline floor: a frame with zero particles has a p50 of 4.25 ms (clear, tone map, upload, present, and loop). The best possible speedup for this pipeline is about 3.15×.
- Display bound: a 60 Hz display shows one frame each 16.7 ms.

## The remaining floor

For the CPU path:

- Full frame (7.99 ms) = floor frame (4.25 ms) + particle render (4.72 ms) minus overlap in the share of upload and scene step.
- The floor has these parts:
  - Upload: 1.01 ms to copy 14.7 MB into a Metal texture ring.
  - Present: 1.19 ms for the host GPU draw and fence.
  - Clear and tone map: 1.29 ms for a frame with zero particles.
  - Loop and scene step: the rest.
- The upload and the present are calls inside the `pkg/ui` host. The app cannot show a new frame without them.
- The renderer has two parallel phases. Projection does about 30 floating-point operations for each particle. At 1440p, the splat kernel has 25 taps for each particle (4.9M taps per frame), and each tap adds three u16 channels.
- The single-thread 8-bit renderer took 9.3 ms. The current linear, tone-mapped renderer takes 4.7 ms for the render phase on 10 workers.

## GPU prototype

The prototype (`./bloody_hopalong --bench` prints the GPU sections) draws particles in a Metal post pass on the `pkg/ui` target texture.

- Orbit points live in shared Metal buffer slots. Sets with the same snapshot version and subset use the same offset. Only new `(version, subset)` pairs copy points. When no set wraps, the send costs 0–1 µs.
- The galaxy sprite is the whole 128 px image box-filtered 4× to 32×32. The shader maps the same central sprite fraction as the CPU kernel cells and sets the point size from the CPU splat radius, so the two paths match in size and brightness. The fragment shader discards only sprite alpha below 0.02, so the soft halo stays visible.
- Point primitives replace four-vertex billboards: one vertex for each particle, with `[[point_size]]` and `[[point_coord]]`. On ultrawide frames the point size follows the wider horizontal span, and fragments outside the vertical span are discarded.
- The particle pass writes to an RGBA16F offscreen texture with additive blending. The texture is full resolution up to 2M particles, half resolution above 2M, and quarter resolution above 4M; the composite pass upsamples with the linear sampler.
- The composite pass samples that texture over the full frame and adds the tone-mapped colour (`c / (1 + c)`) to the target with `One/One` blending.
- The FPS overlay is a rounded pill sized from its text. The particle shader masks the full panel rectangle and the full pill rectangle from shared layout helpers, so the mask cannot drift from the UI.
- The prototype uses the Mac host post-pass callback `blood_mac_set_post_pass`. The type is pinned to the Blood 0.0.19 `pkg/ui/mac/ui_abi.h` ABI with a compile-time assertion in `ffi/gpu_mac.m`. Other targets use `ffi/gpu_stub.c`, which draws nothing, and `--bench` skips the GPU sections with a message.

## CPU/GPU visual parity

On current code with deterministic orbit shape, a headless 2560×1440 comparison used the same `--seed 42 --steps 3 --dt 0.016` command for `--cpu` and `--gpu`:

| Metric | CPU | GPU |
|--------|-----|-----|
| Mean absolute channel difference (GPU vs CPU) | 4.87 levels | |
| Lit pixels (channel > 16) | 28.91% | 28.75% |
| Lit pixels shared with CPU | | 90.1% of CPU lit |
| Mean brightness ratio (GPU / CPU) | | 0.971 |

The automated test `gpu frame matches cpu frame for a fixed seeded scene` compares a frozen 196k scene at 640×360 and asserts a mean channel difference below 18 levels and lit overlap above 60% (observed 13.2 levels and 87.4%). The 2560×1440 CPU and GPU PNGs were also compared by eye: they show the same orbit pattern, colors, particle positions, soft halo, and brightness.

## Rust reference benchmark

The original Rust Hopalong Visoxide repository has a Criterion suite (`cargo bench --bench sim_perf`). Upstream `master` no longer compiles that bench because `build_instances_into` was removed without a bench update, so the run used commit `3395d72`, the last commit where it builds. The run used a 1 s warm-up, 2 s measurement, 20 samples on the same M1 Pro:

| Benchmark | Mean | Covers |
|-----------|------|--------|
| `generate_orbit` small 1×1,000 | 12.87 µs | Orbit generation |
| `generate_orbit` medium 5×4,000 | 256.9 µs | Orbit generation |
| `generate_orbit` large 10×10,000 | 1.311 ms | Orbit generation |
| `build_instances` default 196k | 505.6 µs | CPU instance packing |
| `build_instances` small 9k | 23.43 µs | CPU instance packing |
| `sim_update` single step 196k | 3.31 µs | Simulation step |
| `sim_update` 60 frames 196k | 5.88 µs | Simulation step |
| `hsv_to_rgba` 12 conversions | 54.2 ns | Color conversion |
| `full_rebuild` default 196k | 375.6 µs | Orbit + set rebuild |
| `full_rebuild` small 9k | 42.15 µs | Orbit + set rebuild |

This suite does not measure GPU or CPU frame rendering, so its numbers do not compare directly with the Blood frame tables above.

## Limits of this evidence

- No measurement can show absolute optimality. These numbers are measured lower bounds for this pipeline on this machine.
- Frame times vary with CPU frequency, GPU frequency, and background load. The benchmark prints p50, p95, p99, and minimum for each stage.
- Vertex and fragment time are not separated with Metal timestamps. The benchmark prints the full command-buffer GPU time as `gpu-pass` for each sweep point, and the frame time includes it.
- When the shared host is busy, `present` p50 rises far above its ~1.2 ms minimum and all frame times become unreliable. `--bench` prints a warning when `present` p50 is more than 3× its minimum or more than 3 ms above it; check the `present` p50 before you record a run.
