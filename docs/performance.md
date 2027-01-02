# Performance

## Scope and setup

- Target: one app frame at 1280×720 points on a 2× display. That is 2560×1440 device pixels and 14,745,600 bytes per RGBA8 frame.
- Default scene: 196,000 particles (7 levels × 7 subsets × 4000 points).
- Machine: Apple M1 Pro (8 performance cores and 2 efficiency cores, 10 workers), macOS 27.2.1, Blood 0.0.19 release build, headless Metal host.
- Code commit: `0f0c968`.
- Command: `blood build && ./bloody_hopalong --bench`.
- Samples: 101 warmed frames for the main sections, 31 samples for each GPU sweep point and CPU band count.
- Reference: 13.4 ms per frame (240 frames in 3.2 s, headless scripted run, before the parallel renderer).

## Recorded run

Times are in microseconds.

| Stage | p50 | p95 | p99 | Minimum |
|-------|-----|-----|-----|---------|
| CPU render (project + band sort + splat + tone) | 2235 | 2775 | 2975 | 1922 |
| CPU clear + tone map (0 particles) | 885 | 1116 | 1403 | 777 |
| CPU upload (`replace_image`) | 963 | 1377 | 1748 | 901 |
| CPU present (UI frame) | 1216 | 1983 | 2839 | 1157 |
| CPU full frame (196k: render + upload + present) | 5412 | 7652 | 8804 | 4810 |
| CPU floor frame (0 particles) | 3795 | 4625 | 5030 | 3489 |
| GPU send (pack + upload) | 0 | 0 | 1 | 0 |
| GPU full frame (196k) | 1331 | 1679 | 1891 | 1284 |

- Same-run CPU baseline: full frame p50 = 5412 µs (2.48× faster than the 13.4 ms reference).
- The 196k GPU frame is 4.07× faster than the same-run CPU full frame (5412 µs / 1331 µs).
- Write bandwidth: 31.4 GB/s for a 64 MiB fill with 16-byte stores on all workers in this run (26–34 GB/s across shared-host runs).
- Host condition check: `present` p50 = 1216 µs, close to its 1157 µs minimum, so this run is clean. The shared host fluctuates; interleaved A/B tables below are the reliable comparison.

### CPU render stages

Inside `Rasterizer.render`, average / minimum over the 101 warmed renders:

| Stage | Average (µs) | Minimum (µs) | Work |
|-------|--------------|--------------|------|
| Prep | 2 | 1 | fog LUT check, band map, kernel weights |
| Project + band sort | 457 | 367 | 196,000 particles: rotate, perspective divide, fog lookup, cull, group 512-particle chunk splats by band |
| Clear + splat | 1099 | 799 | clear 22 MB u16 accumulation, add 165,540 splats × 5 rows × 5 taps × 3 channels |
| Tone map | 837 | 656 | map 3.69M pixels through the 64K LUT to RGBA8 |

The minimum stage times sum to 1823 µs; the render minimum is 1922 µs in the same run.

### CPU band sweep

Render only, 196,000 particles, 31 samples:

| Band count | p50 (µs) | p95 (µs) |
|------------|----------|----------|
| 10 | 2795 | 3393 |
| 20 | 2252 | 2647 |
| 35 | 2336 | 2734 |
| 50 | 2194 | 2435 |
| 70 | 2363 | 2682 |

The default band count is five bands for each worker (50 bands on 10 workers). Smaller bands keep each band's accumulation slice cache-friendly and give 50 independent band tasks for load balance.

### 4K CPU render (SIMD vs scalar 7x7 kernel)

Render only, 3840×2160 buffer, 196,000 particles, 31 samples. The 4K buffer height gives a 7×7 splat grid (7 taps per axis), which uses the SIMD row path; `scalar_rows` forces the scalar fallback.

| Path | p50 (µs) | p95 (µs) | Minimum (µs) |
|------|----------|----------|--------------|
| SIMD rows (7×7) | 3623 | 4887 | 3138 |
| Scalar fallback | 5213 | 6981 | 4552 |

SIMD rows cut the 4K render p50 by 30% and its minimum by 31%. Tests check bit-exact equality with the scalar path at 1280×720 (3×3), 2560×1440 (5×5), and 3840×2160 (7×7).

### GPU particle sweep

Full frame (send + scene step + present) and command-buffer GPU time, 31 samples per count. `gpu-pass` is the median and p95 of `MTLCommandBuffer.GPUEndTime - GPUStartTime` across the sampled frames.

| Particles | Sets × points | Frame p50 (µs) | Frame p95 (µs) | Frame p99 (µs) | GPU pass p50 (µs) | GPU pass p95 (µs) |
|-----------|---------------|----------------|----------------|----------------|-------------------|-------------------|
| 196,000 | 7 × 7 × 4,000 | 1407 | 1618 | 1853 | 1062 | 1347 |
| 490,000 | 7 × 7 × 10,000 | 2297 | 2734 | 2751 | 1988 | 2316 |
| 980,000 | 7 × 7 × 20,000 | 4162 | 4624 | 4658 | 3818 | 4286 |
| 2,450,000 | 7 × 7 × 50,000 | 5865 | 6714 | 7140 | 5512 | 6203 |
| 5,000,000 (UI maximum) | 10 × 10 × 50,000 | 6607 | 6929 | 6934 | 6197 | 6548 |

Both the 2.45M and 5M frames have p95 below the 16.7 ms period of a 60 Hz display (6.7 ms and 6.9 ms).

### GPU stage profile (Metal timestamps)

The particle render pass and the composite render pass attach a shared timestamp counter sample buffer at the stage boundaries (`startOfVertexSampleIndex`, `endOfVertexSampleIndex`, `startOfFragmentSampleIndex`, `endOfFragmentSampleIndex`). Each timestamp pair gives the vertex-stage span and fragment-stage span of that pass. `composite` is the composite pass vertex plus fragment span; `gpu-pass` is the whole command-buffer GPU time. Counters are enabled only for this section; hardware sampling events are inserted, so these numbers are for attribution (they run within noise of the counter-free sweep above). Median over 15 samples, microseconds:

| Particles | Vertex stage (µs) | Fragment stage (µs) | Composite pass (µs) | GPU pass (µs) |
|-----------|-------------------|---------------------|---------------------|---------------|
| 196,000 | 384 | 310 | 124 | 1055 |
| 490,000 | 1013 | 780 | 174 | 2009 |
| 980,000 | 1909 | 1722 | 212 | 3925 |
| 2,450,000 | 1442 | 3558 | 132 | 5214 |
| 5,000,000 | 1634 | 4429 | 118 | 6275 |

What the split shows:

- At 196k–980k particles the vertex-stage span and fragment-stage span are about equal (for example 1909 and 1722 µs at 980k).
- At 2.45M and 5M the fragment stage dominates (3558 vs 1442 µs at 2.45M; 4429 vs 1634 µs at 5M).
- The vertex-stage span grows with the point's pixel footprint even though per-vertex ALU work is constant; on this tile-based GPU the span between the start and end of vertex sampling includes point-primitive binning/setup, which shrinks as the accumulation factor shrinks the point size (5 px at full resolution, 2.5 px at half, 1.25 px at quarter).
- The composite pass is 118–212 µs, and the remaining GPU pass time is the host UI pass (about 0.6 ms) plus barriers.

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

## Before and after (e416604 → 6fa9949)

Five alternating pairs of the pre-optimization binary (`e416604`) and the current binary (`6fa9949`) on `--bench`, median of the per-run p50 values. The shared host was busy during this run (see the higher CPU medians than the clean recorded run above), so the relative deltas are the signal; upload and present are host calls inside `pkg/ui` and stay flat.

| Metric | Before (µs) | After (µs) | Change |
|--------|-------------|------------|--------|
| CPU render p50 | 4548 | 2308 | −49% |
| CPU render minimum | 3902 | 1905 | −51% |
| CPU clear + tone map p50 | 1302 | 908 | −30% |
| CPU full frame p50 | 8153 | 5319 | −35% |
| CPU full frame minimum | 6879 | 4720 | −31% |
| CPU floor frame p50 | 4201 | 3816 | −9% |
| CPU upload p50 | 979 | 982 | +0.3% |
| CPU present p50 | 1226 | 1273 | +4% (noise) |
| 4K CPU render p50 | 8771 | 3569 | −59% |
| GPU pass 196k p50 | 1080 | 1062 | −2% |
| GPU pass 490k p50 | 2150 | 2045 | −5% |
| GPU pass 980k p50 | 4227 | 4192 | −1% |
| GPU pass 2.45M p50 | 5742 | 5535 | −4% |
| GPU pass 5M p50 | 7248 | 6571 | −9% |
| GPU frame 5M p50 | 7590 | 7085 | −7% |

- The 4K before number is the old scalar renderer. After uses the SIMD row path; in the same runs the after binary's forced-scalar fallback measured 5167 µs, so SIMD alone is 5167 → 3569 µs (−31%) while the full before → after change is −59%.
- The 196k–980k GPU pass gains come from the fragment uniform hoisting and fast vertex distance (about 2–5% each); 2.45M and 5M gain 4% and 9%. GPU frame p50 falls 3–7% across the sweep.
- Metal stage-boundary timestamps after the change put the 5M GPU pass at 1,648 µs vertex + 4,477 µs fragment + 122 µs composite + 239 µs other; the fragment stage dominates at scale.

## Interleaved A/B checks

The shared host is noisy, so changes are validated with alternating pairs of binaries on `--bench`.

### CPU fast path (`e416604` → `51f2a2a`)

Four alternating pairs; median of the four runs:

| Metric | Before (µs) | After (µs) | Change |
|--------|-------------|------------|--------|
| CPU render p50 | 4180 | 2334 | −44% |
| CPU render minimum | 3899 | 1930 | −51% |
| CPU clear + tone map p50 | 1276 | 862 | −32% |
| CPU full frame p50 | 7529 | 5178 | −31% |
| CPU floor frame p50 | 4131 | 3763 | −9% |
| CPU upload p50 | 900 | 899 | unchanged |
| CPU present p50 | 1208 | 1212 | unchanged |

### GPU fragment uniform hoisting (`51f2a2a` → `0f0c968`)

Four alternating pairs; median of the four runs. `sN` is the GPU pass p50 of sweep point N; `frN` is the fragment-stage span from the Metal stage profile.

| Metric | Before (µs) | After (µs) | Change |
|--------|-------------|------------|--------|
| Sweep pass 196k | 1078 | 1055 | −2.2% |
| Sweep pass 490k | 2052 | 2007 | −2.2% |
| Sweep pass 980k | 3982 | 3884 | −2.5% |
| Sweep pass 2.45M | 5638 | 5440 | −3.5% |
| Sweep pass 5M | 6976 | 6268 | −10.2% |
| Fragment stage 2.45M | 3901 | 3664 | −6.1% |
| Fragment stage 5M | 5208 | 4536 | −12.9% |

The rendered frame differs from the previous shader by a mean of 0.0013 channel levels. The earlier fast-distance vertex change cut the GPU pass by about 6% at 2.45M and 3.5% at 5M; that measurement is kept in the `51f2a2a` record above.

## Changes that gave the speedup

### GPU counters, fragment uniforms, and wider SIMD kernels (commit `0f0c968`)

1. Metal stage-boundary timestamps: a shared `MTLCounterSampleBuffer` (timestamp counter set) is attached to the particle and composite render passes at the four stage-boundary indices. The completion handler resolves the buffer and stores the vertex, fragment, and composite spans. `--bench` prints a dedicated stage profile; counters stay off during the normal sweep.
2. Fragment uniform hoisting: the host precomputes the UV scale/bias, the allowed `point_coord.y` range, and the mask inverse scale into two new uniform vectors (`uv_rect`, `limits`). The fragment shader drops per-fragment divisions and the `params` varying (`VOut` shrinks from 48 to 32 bytes); it computes `a * a * tint` since the sprite stores equal luminance in every channel. Result: −10% GPU pass at 5M, −3.5% at 2.45M, −2.2% at 196k.
3. The SIMD row splat path now covers square 3×3 (720p buffers), 5×5 (1440p), and 7×7 (4K) kernels. The 7×7 row is two 16-lane `u16x16` adds (five pixels then two pixels at +15 lanes) over rows padded by 32 u16 lanes. Each width has an unrolled row loop with a fixed weight array so weight loads have no bounds checks. 4K CPU render p50 drops from 5213 to 3623 µs.
4. `fast_distance_sq` in `gpu.blood` mirrors the shader's fast distance for tests: over distances 1e-3..1e4 the worst relative error is 4.7e-6 and the default-density fog error stays below 5e-5. Tests assert those bounds, clamp/finite edge cases, and that the shader source still holds the constant and two Newton steps.

### CPU fast path (commit `51f2a2a`)

1. Projection workers group each 512-particle chunk's visible splats into per-band slices in the chunk header. Band workers read only the slice for their band. This removes the serial count pass, prefix sum, and scatter pass (about 1.0 ms single-threaded) and the global bucket array; projection walls carry the small per-chunk counting sort.
2. The 5×5 splat grid uses SIMD row adds (the next pass generalizes this to 3×3, 5×5, and 7×7). A row of five taps is 15 u16 channels (5 pixels × 3 channels); accumulation rows carry padding past the last pixel so one 16-lane load, saturating add, and store updates the whole row. The nine kernel rows' weights come from a fixed 25-entry array; the five rows are unrolled. The test `5x5 SIMD row path matches the scalar splat path at 2560x1440` checks bit-exact equality with the scalar loop, which stays for other radii.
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
- Splat phase: 165,540 splats × 5 rows = about 828,000 row updates. Each row update is 15 scalar multiplies, one 16-lane vector add, one 32-byte load and store, and a few bounds checks. At 0.80 ms minimum that is about 1.0 ns per row across 10 workers.
- Tone phase: 22.3 MB accumulation read plus 14.7 MB RGBA8 write in 0.64 ms is about 58 GB/s effective, close to what the shared memory system gives the cores; the 64K LUT stays in L1/L2.
- Projection phase: 196,000 particles with rotate, perspective divide, bounds, fog lookup, cull, and per-chunk band grouping in 0.36–0.39 ms.

For the GPU path:

- The UI present pass alone measures about 0.61 ms of GPU time; clear plus composite adds about 0.085 ms.
- Particles add 0.44 ms at 196k (1055 µs total pass), 4.6 ms at 2.45M (5208 µs), and 6.0 ms at 5M (6665 µs).
- Stage profiles show the fragment stage dominating at 2.45M and 5M (3558 vs 1442 µs and 4429 vs 1634 µs), while vertex and fragment are about equal from 196k to 980k. Hoisting uniform math out of the fragment shader cut the 5M GPU pass by 10% and its fragment stage by 13%.
- Removing the fragment texture sample or the alpha test did not change the pass measurably. Restricting the accumulation write mask to RGB made 980k–5M slower by 3–5% and was reverted. A half-precision `length` variant culled particles and was rejected.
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
| Mean absolute channel difference (GPU vs CPU) | 4.85 levels | |
| Lit pixels (channel > 16) | 28.57% | 28.46% |
| Lit pixels shared with CPU | | 90.0% of CPU lit |
| Mean brightness ratio (GPU / CPU) | | 0.972 |

These values are on current code with the fast-distance vertex path, precomputed-linear-color metadata, and the far-wrap fade-in (a returned set fades from zero over its first 900 units of travel; the GPU applies the same fade through metadata alpha). The automated test `gpu frame matches cpu frame for a fixed seeded scene` compares a frozen 196k scene at 640×360 and asserts a mean channel difference below 18 levels and lit overlap above 60% (observed 13.2 levels and 87.4%). The 2560×1440 CPU and GPU PNGs were also compared by eye: they show the same orbit pattern, colors, particle positions, soft halo, and brightness.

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
- Metal stage-boundary timestamps split the particle pass into vertex-stage and fragment-stage spans on devices that support `MTLCounterSamplingPointAtStageBoundary` (the M1 Pro exposes only the timestamp counter set, not StageUtilization). The spans include rasterization/bin setup between the sampling points, so they attribute time between stages rather than isolating shader ALU cycles. Without that support the bench prints `gpu stage profile: skipped`.
- When the shared host is busy, `present` p50 rises far above its ~1.2 ms minimum and all frame times become unreliable. `--bench` prints a warning when `present` p50 is more than 3× its minimum or more than 3 ms above it; check the `present` p50 before you record a run.
- The GPU fast-distance approximation is validated by per-value tests of the mirrored Blood function (`fast_distance_sq`) and a shader-source sync check, plus the CPU/GPU parity comparison; the shader itself is not executed in a per-value unit test.
- CPU/GPU parity is a sampled comparison (mean channel difference and lit overlap), not a per-pixel bit-exact check; sprite sampling and fast math differ slightly between the two renderers.
