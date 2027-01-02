# Performance

## Scope and setup

- Target: one app frame at 1280×720 points on a 2× display. That is 2560×1440 device pixels and 14,745,600 bytes per RGBA8 frame.
- Default scene: 196,000 particles (7 levels × 7 subsets × 4000 points).
- Machine: Apple M1 Pro (8 performance cores and 2 efficiency cores, 10 workers), macOS 27.2.1, Blood 0.0.19 release build, headless Metal host.
- Code commit: `51f2a2a`.
- Command: `blood build && ./bloody_hopalong --bench`.
- Samples: 101 warmed frames for the main sections, 31 samples for each GPU sweep point and CPU band count.
- Reference: 13.4 ms per frame (240 frames in 3.2 s, headless scripted run, before the parallel renderer).

## Recorded run

Times are in microseconds.

| Stage | p50 | p95 | p99 | Minimum |
|-------|-----|-----|-----|---------|
| CPU render (project + band sort + splat + tone) | 2097 | 2707 | 3039 | 1823 |
| CPU clear + tone map (0 particles) | 839 | 1023 | 1200 | 753 |
| CPU upload (`replace_image`) | 876 | 922 | 1161 | 860 |
| CPU present (UI frame) | 1225 | 1560 | 1873 | 1175 |
| CPU full frame (196k: render + upload + present) | 5236 | 7279 | 7464 | 4776 |
| CPU floor frame (0 particles) | 3735 | 3841 | 3855 | 3282 |
| GPU send (pack + upload) | 0 | 0 | 1 | 0 |
| GPU full frame (196k) | 1309 | 1369 | 1388 | 1250 |

- Same-run CPU baseline: full frame p50 = 5236 µs (2.56× faster than the 13.4 ms reference; 1.53× faster than the 7989 µs full frame in the previous record).
- The 196k GPU frame is 4.00× faster than the same-run CPU full frame (5236 µs / 1309 µs).
- Write bandwidth: 25.6 GB/s for a 64 MiB fill with 16-byte stores on all workers in this run (26–34 GB/s across shared-host runs).
- Host condition check: `present` p50 = 1225 µs, close to its 1175 µs minimum, so this run is clean.

### CPU render stages

Inside `Rasterizer.render`, average / minimum over the 101 warmed renders:

| Stage | Average (µs) | Minimum (µs) | Work |
|-------|--------------|--------------|------|
| Prep | 1 | 1 | fog LUT check, band map, kernel weights |
| Project + band sort | 393 | 362 | 196,000 particles: rotate, perspective divide, fog lookup, cull, group 512-particle chunk splats by band |
| Clear + splat | 1020 | 837 | clear 22 MB u16 accumulation, add 165,540 splats × 5 rows × 5 taps × 3 channels |
| Tone map | 674 | 636 | map 3.69M pixels through the 64K LUT to RGBA8 |

The minimum stage times sum to 1836 µs, which matches the 1823 µs minimum render.

### CPU band sweep

Render only, 196,000 particles, 31 samples:

| Band count | p50 (µs) | p95 (µs) |
|------------|----------|----------|
| 10 | 2457 | 2699 |
| 20 | 2207 | 2399 |
| 35 | 2067 | 2318 |
| 50 | 2041 | 2257 |
| 70 | 2092 | 2282 |

The default band count is five bands for each worker (50 bands on 10 workers). Smaller bands keep each band's accumulation slice cache-friendly and give 50 independent band tasks for load balance.

### GPU particle sweep

Full frame (send + scene step + present) and command-buffer GPU time, 31 samples per count. `gpu-pass` is the median and p95 of `MTLCommandBuffer.GPUEndTime - GPUStartTime` across the sampled frames.

| Particles | Sets × points | Frame p50 (µs) | Frame p95 (µs) | Frame p99 (µs) | GPU pass p50 (µs) | GPU pass p95 (µs) |
|-----------|---------------|----------------|----------------|----------------|-------------------|-------------------|
| 196,000 | 7 × 7 × 4,000 | 1389 | 1469 | 1483 | 1055 | 1106 |
| 490,000 | 7 × 7 × 10,000 | 2286 | 2359 | 2385 | 1967 | 2020 |
| 980,000 | 7 × 7 × 20,000 | 4146 | 4315 | 4316 | 3818 | 3970 |
| 2,450,000 | 7 × 7 × 50,000 | 5574 | 5765 | 5832 | 5208 | 5448 |
| 5,000,000 (UI maximum) | 10 × 10 × 50,000 | 7029 | 7387 | 7422 | 6665 | 6962 |

Both the 2.45M and 5M frames have p95 below the 16.7 ms period of a 60 Hz display (5.8 ms and 7.4 ms).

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

## Interleaved A/B check

The shared host is noisy, so old (`e416604`) and new (`51f2a2a`) binaries ran in four alternating pairs on `--bench`. Median of the four runs:

| Metric | Before (µs) | After (µs) | Change |
|--------|-------------|------------|--------|
| CPU render p50 | 4180 | 2334 | −44% |
| CPU render minimum | 3899 | 1930 | −51% |
| CPU clear + tone map p50 | 1276 | 862 | −32% |
| CPU full frame p50 | 7529 | 5178 | −31% |
| CPU floor frame p50 | 4131 | 3763 | −9% |
| CPU upload p50 | 900 | 899 | unchanged |
| CPU present p50 | 1208 | 1212 | unchanged |
| GPU full frame p50 (196k) | 1310 | 1319 | unchanged within noise |

GPU particle math changed little at 196k because the fixed UI pass dominates there. At 2.45M and 5M particles, the fast-distance vertex path cut the GPU pass by about 6% and 3.5% (for example 5655 → 5267 µs at 2.45M in three-run medians before the final sweep format change).

## Changes that gave the speedup

### Current fast path (commit `51f2a2a`)

1. Projection workers group each 512-particle chunk's visible splats into per-band slices in the chunk header. Band workers read only the slice for their band. This removes the serial count pass, prefix sum, and scatter pass (about 1.0 ms single-threaded) and the global bucket array; projection walls carry the small per-chunk counting sort.
2. The 5×5 splat grid uses SIMD row adds. A row of five taps is 15 u16 channels (5 pixels × 3 channels); accumulation rows carry 16 extra u16 of padding so one 16-lane load, saturating add, and store updates the whole row. The nine kernel rows' weights come from a fixed 25-entry array; the five rows are unrolled. The test `5x5 SIMD row path matches the scalar splat path at 2560x1440` checks bit-exact equality with the scalar loop, which stays for other radii.
3. `@overflow(wrap)` on `Rasterizer.render` removes checked-arithmetic branches from the projection, splat, and tone-map loops. Saturation uses inline `min<u32>` instead of `std.u16.saturating_add`, which compiled to an out-of-line function call in each tap (three calls per tap; removing those calls cut render p50 from about 4.4 ms to 3.1 ms before the SIMD row path).
4. A row-to-band lookup table replaces integer division in the per-splat band range math.
5. The tone map writes one 32-bit store for each pixel (`store_u32_le_slice`) instead of four byte stores. Clear + tone map dropped from 1276 to about 840 µs.
6. GPU: per-set color is packed as linear light times exposure on the CPU, so the vertex shader applies fog only. The vertex shader replaces `length(d)` with a fast distance (bit-hack inverse square root plus two Newton steps, about 1e-5 relative error); the rendered image differs from the exact path by a mean of 0.006 channel levels.
7. `--bench` samples the CPU render stages and prints GPU pass p50/p95 over all sweep samples instead of the last frame only.

### Earlier work

1. Projection phase: workers project fixed 512-particle chunks into compact splat records.
2. Band workers: each worker clears its band slice with 16-byte SIMD zero stores and adds splats into a u16 fixed-point linear buffer, then maps each channel through a 64K tone-map lookup table to sRGB.
3. Splat radius comes from frame height (3×3 at 720p, 5×5 at 1440p), the particle size multiplier, and the width on ultrawide frames. Kernel weights are 8-bit fractions sampled from the galaxy sprite.
4. Shared snapshots: particle sets hold a snapshot slot and subset index. A wrap changes the slot and copies no point storage. Empty snapshot slots are recycled so long runs stay bounded. The GPU uploads each `(snapshot version, subset)` array one time and points metadata at its offset.
5. GPU accumulation: the particle pass accumulates linear light into an RGBA16F offscreen texture with additive blending. A composite pass applies the shared tone curve `c / (1 + c)` into the sRGB target. Accumulation runs at full resolution up to 2M particles, half above 2M, and quarter above 4M; the composite pass upsamples with the linear sampler.
6. GPU draws: one point primitive for each particle for each set, with `[[point_size]]` and `[[point_coord]]`. The vertex shader culls behind-camera and faint particles and sets the point size from the CPU radius.
7. GPU setup: shader library and pipelines compile during `prewarm`, before the first visible frame. Metadata uses a four-slot buffer ring.
8. Bulk allocation for pixel, splat, and accumulation buffers (`Vec.zeroed_u8`, `Vec.filled`).
9. UI scene reuse: the loop presents the same scene while only the frame texture changes. FPS text refreshes at 2 Hz, the orbit countdown from the panel at 4 Hz, and frame pacing uses an absolute 60 Hz deadline.

## Bounds and the remaining floor

The 1000× target is 13.4 µs per frame, or about 74,600 frames per second.

- Memory write bound: one 14.7 MB frame in 13.4 µs needs 1100 GB/s. Measured byte-store bandwidth is 25.6–33.6 GB/s. This count covers one write of the frame only; upload and present add more memory traffic.
- Per particle bound: 13.4 µs / 196,000 particles = 68 ps per particle. At 3.5 GHz that is 0.24 cycles per particle. Reading only the 8-byte orbit points (1.57 MB) in 13.4 µs needs 117 GB/s.
- Per pixel bound: 3.69M pixels in 13.4 µs = 275 pixels per nanosecond.
- Measured pipeline floor: a frame with zero particles has p50 3.74 ms (upload, present, empty render, loop). The best possible speedup for this pipeline is about 3.6×.
- Display bound: a 60 Hz display shows one frame each 16.7 ms.

For the CPU path:

- Full frame (5.24 ms) = floor frame (3.74 ms) + particle work (2.10 ms render minus the 0.84 ms empty render).
- The floor has these parts:
  - Upload: 0.88 ms to copy 14.7 MB into a Metal texture ring (about 16.7 GB/s effective through the host call).
  - Present: 1.23 ms for the host UI draw and fence.
  - Clear and tone map: 0.84 ms for a frame with zero particles.
  - Loop and scene step: the rest (about 0.8 ms).
- The upload and the present are calls inside the `pkg/ui` host. The app cannot show a new frame without them.
- Render stages at 196k: projection 0.39 ms, splat 1.02 ms, tone map 0.67 ms (averages; minima 0.36, 0.84, 0.64 ms).
- Splat phase: 165,540 splats × 5 rows = about 828,000 row updates. Each row update is 15 scalar multiplies, one 16-lane vector add, one 32-byte load and store, and a few bounds checks. At 0.84 ms minimum that is about 1.0 ns per row across 10 workers.
- Tone phase: 22.3 MB accumulation read plus 14.7 MB RGBA8 write in 0.64 ms is about 58 GB/s effective, close to what the shared memory system gives the cores; the 64K LUT stays in L1/L2.
- Projection phase: 196,000 particles with rotate, perspective divide, bounds, fog lookup, cull, and per-chunk band grouping in 0.36–0.39 ms.

For the GPU path:

- The UI present pass alone measures about 0.61 ms of GPU time; clear plus composite adds about 0.085 ms.
- Particles add 0.44 ms at 196k (1055 µs total pass), 4.6 ms at 2.45M (5208 µs), and 6.0 ms at 5M (6665 µs).
- The vertex stage is ALU-bound at high counts: removing fog and tint math cut the pass by about 18% at 2.45M and 11% at 5M. Replacing `length()` with the fast distance saved about 6% at 2.45M and 3.5% at 5M. Removing the fragment texture sample or the alpha test did not change the pass measurably. Restricting the accumulation write mask to RGB made 980k–5M slower by 3–5% and was reverted.
- Adaptive accumulation resolution (full up to 2M, half above 2M, quarter above 4M) is the main lever at scale; the point size follows `scale / factor`.

## GPU prototype

The prototype (`./bloody_hopalong --bench` prints the GPU sections) draws particles in a Metal post pass on the `pkg/ui` target texture.

- Orbit points live in shared Metal buffer slots. Sets with the same snapshot version and subset use the same offset. Only new `(version, subset)` pairs copy points. When no set wraps, the send costs 0–1 µs.
- Metadata carries z, sin/cos rotation, orbit offset, linear light color times exposure, and alpha.
- The galaxy sprite is the whole 128 px image box-filtered 4× to 32×32. The shader maps the same central sprite fraction as the CPU kernel cells and sets the point size from the CPU splat radius, so the two paths match in size and brightness. The fragment shader discards only sprite alpha below 0.02, so the soft halo stays visible.
- Point primitives replace four-vertex billboards: one vertex for each particle, with `[[point_size]]` and `[[point_coord]]`. On ultrawide frames the point size follows the wider horizontal span, and fragments outside the vertical span are discarded.
- The particle pass writes to an RGBA16F offscreen texture with additive blending. The texture is full resolution up to 2M particles, half resolution above 2M, and quarter resolution above 4M; the composite pass upsamples with the linear sampler.
- The composite pass samples that texture over the full frame and adds the tone-mapped color (`c / (1 + c)`) to the target with `One/One` blending.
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

These values are unchanged after the fast-distance and precomputed-linear-color changes. The automated test `gpu frame matches cpu frame for a fixed seeded scene` compares a frozen 196k scene at 640×360 and asserts a mean channel difference below 18 levels and lit overlap above 60% (observed 13.2 levels and 87.4%). The 2560×1440 CPU and GPU PNGs were also compared by eye: they show the same orbit pattern, colors, particle positions, soft halo, and brightness.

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
- Frame times vary with CPU frequency, GPU frequency, and background load. The benchmark prints p50, p95, p99, and minimum for each stage. Single-run comparisons on this shared host can mislead; the A/B table above uses four alternating pairs.
- Vertex and fragment time are not separated with Metal timestamps. The benchmark prints command-buffer GPU time (`gpu-pass` p50/p95 over the sampled frames) for each sweep point, and the frame time includes it.
- When the shared host is busy, `present` p50 rises far above its ~1.2 ms minimum and all frame times become unreliable. `--bench` prints a warning when `present` p50 is more than 3× its minimum or more than 3 ms above it; check the `present` p50 before you record a run.
- The GPU fast-distance approximation is validated by the parity comparison above, not by a bit-exact per-value test.
