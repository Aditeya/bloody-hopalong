# Performance

## Scope and setup

- Target: one app frame at 1280×720 points on a 2× display. That is 2560×1440 device pixels and 14,745,600 bytes per RGBA8 frame.
- Default scene: 196,000 particles (7 levels × 7 subsets × 4000 points).
- Machine: Apple M1 Pro (8 performance cores and 2 efficiency cores, 10 workers), macOS 27.2.1, Blood 0.0.19 release build, headless Metal host.
- Code commit: `ad24ddb`.
- Command: `blood build && ./bloody_hopalong --bench`.
- Samples: 101 warmed frames for the main sections, 31 samples for each GPU sweep point and CPU band count.
- Reference: 13.4 ms per frame (240 frames in 3.2 s, headless scripted run, before the parallel renderer).

The machine was shared with other desktop processes during the recorded run. Frame times include scheduler noise, so the p95 and p99 columns are larger than the p50 column.

## Recorded run

| Stage | p50 (µs) | p95 (µs) | p99 (µs) | Minimum (µs) |
|-------|----------|----------|----------|--------------|
| CPU render (project + splat, 196k) | 5580 | 6436 | 7056 | 4656 |
| CPU clear + tone map (0 particles) | 1306 | 1721 | 1763 | 1229 |
| CPU upload (`replace_image`) | 1169 | 1348 | 1432 | 925 |
| CPU present (UI frame) | 1374 | 1851 | 3552 | 1139 |
| CPU full frame (196k) | 9359 | 11526 | 25206 | 7684 |
| CPU floor frame (0 particles) | 5116 | 6502 | 6977 | 4284 |
| GPU send (pack + upload) | 0 | 0 | 1 | 0 |
| GPU full frame (196k) | 1956 | 2445 | 2525 | 1557 |

- Same-run CPU baseline: full frame p50 = 9359 µs (1.43× faster than the 13.4 ms reference).
- The 196k GPU frame is 4.78× faster than the same-run CPU full frame (9359 µs / 1956 µs).
- Write bandwidth: 23.2 GB/s for a 64 MiB fill with 16-byte stores on all workers in this recorded run. Across runs on the shared machine it measured 23–87 GB/s.

### CPU band sweep

Render only, 196,000 particles, 31 samples:

| Band count | p50 (µs) | p95 (µs) |
|------------|----------|----------|
| 10 | 7131 | 7501 |
| 20 | 5352 | 5818 |
| 40 | 5191 | 5607 |

The default band count is two bands for each worker (20 bands on 10 workers).

### GPU particle sweep

Full frame (send + scene step + present), 31 samples:

| Particles | Sets × points | p50 (µs) | p95 (µs) | p99 (µs) |
|-----------|---------------|----------|----------|----------|
| 196,000 | 7 × 7 × 4,000 | 1881 | 2514 | 2650 |
| 490,000 | 7 × 7 × 10,000 | 3777 | 4350 | 4661 |
| 980,000 | 7 × 7 × 20,000 | 6304 | 7341 | 7428 |
| 2,450,000 (old maximum) | 7 × 7 × 50,000 | 15665 | 17248 | 17918 |
| 5,000,000 (UI maximum) | 10 × 10 × 50,000 | 27040 | 30002 | 30025 |

The 2.45M frame fits the 16.7 ms period of a 60 Hz display. The recorded 5M frame does not fit 60 Hz. That sweep predates the half-resolution accumulation change described below.

## After the recorded run: 5M mitigation

The GPU pass now uses an accumulation texture at half width and height when the particle count is above 2,500,000. The composite pass upsamples the result with its linear sampler. The panel and pill mask coordinates use `scale / factor`, and normal counts stay at full resolution. The vertex shader also converts sRGB color and fog once for each vertex instead of once for each fragment.

The benchmark prints a `gpu-pass` timestamp from `MTLCommandBuffer.GPUEndTime - GPUStartTime` for each sweep point. On the shared host during this change, `present` stalled intermittently (p50 6–13 ms against a 1.1 ms minimum), so a clean 5M re-run was not possible. The dense-scene GPU test covers the factor-2 path with 2.6M particles at 640×360.

## Changes that gave the speedup

1. Projection phase: workers project fixed 512-particle chunks into compact splat records. The old layout used one chunk for each particle set, so a 1×1 scene used one worker.
2. Band buckets: a counting pass records the bands each splat touches. A prefix sum gives each projection chunk a disjoint slice in each band. Band workers read only their own splats and do not scan every record in every band.
3. Band count: the renderer derives the band count from the worker count (two bands for each worker) and accepts a benchmark override.
4. Clear and tone map: each band clears its chunk with 16-byte SIMD zero stores. It adds splats into a u16 fixed-point linear buffer. Then it maps each channel through a 64K tone-map lookup table to sRGB. The lookup table replaces one `pow` call for each channel for each pixel.
5. Resolution-independent splats: the splat radius comes from the frame height (3×3 at 720p, 5×5 at 1440p) and the width on ultrawide frames. The kernel uses 8-bit fractional weights.
6. Shared snapshots: particle sets hold a snapshot slot and subset index. A wrap changes the slot and copies no point storage. The GPU uploads each `(snapshot version, subset)` array one time and points metadata at its offset.
7. GPU accumulation: the particle pass accumulates linear light into an RGBA16F offscreen texture with additive blending. A composite pass applies the shared tone curve `c / (1 + c)` into the sRGB target. Above 2.5M particles the accumulation texture uses half resolution; the composite pass upsamples it with the linear sampler. The vertex shader converts sRGB color and fog once for each vertex.
8. GPU draws: one instanced draw for each set removes integer division and modulo from the vertex shader. The vertex shader culls particles behind the camera and particles below the visibility threshold.
9. GPU setup: the shader library and both pipelines compile during `prewarm`, before the first visible frame. Metadata uses a four-slot buffer ring.
10. CPU allocation: pixel, splat, bucket, and accumulation buffers use bulk allocation (`Vec.zeroed_u8`, `Vec.filled`) instead of one push for each element.
11. UI scene reuse: the loop presents the same scene while only the frame texture changes. The FPS text refreshes at 2 Hz, and frame pacing uses an absolute 60 Hz deadline.

## Why a 1000× gain is not possible

The 1000× target is 13.4 µs per frame, or about 74,600 frames per second.

- Memory write bound: one 14.7 MB frame in 13.4 µs needs 1100 GB/s. Measured byte-store bandwidth is 23–87 GB/s, at least 13× lower. This count covers one write of the frame only. The upload and the present add more memory traffic.
- Per particle bound: 13.4 µs / 196,000 particles = 68 ps per particle. At 3.5 GHz, that is 0.24 cycles per particle. To read only the 8-byte orbit points (1.57 MB) in 13.4 µs needs 117 GB/s.
- Per pixel bound: 3.69M pixels in 13.4 µs = 275 pixels per nanosecond.
- Measured pipeline floor: a frame with zero particles has a p50 of 5.1 ms (clear, tone map, upload, present, and loop). The best possible speedup for this pipeline is about 2.6×.
- Display bound: a 60 Hz display shows one frame each 16.7 ms.

## The remaining floor

For the CPU path:

- Full frame (9.36 ms) = floor frame (5.12 ms) + particle render (5.58 ms) minus overlap in the share of upload and scene step.
- The floor has these parts:
  - Upload: 1.17 ms to copy 14.7 MB into a Metal texture ring.
  - Present: 1.37 ms for the host GPU draw and fence.
  - Clear and tone map: 1.31 ms for a frame with zero particles.
  - Loop and scene step: the rest.
- The upload and the present are calls inside the `pkg/ui` host. The app cannot show a new frame without them.
- The renderer has two parallel phases. Projection does about 30 floating-point operations for each particle. At 1440p, the splat kernel has 25 taps for each particle (4.9M taps per frame), and each tap adds three u16 channels.
- The older 8-bit byte-additive renderer took 1.5–2.2 ms for the render phase on 10 workers. The linear accumulation and 25-tap kernel increase the render cost, and the tone-map lookup keeps the full frame below the 16.7 ms display period.

## GPU prototype

The prototype (`./bloody_hopalong --bench` prints the GPU sections) draws particles in a Metal post pass on the `pkg/ui` target texture.

- Orbit points live in shared Metal buffer slots. Sets with the same snapshot version and subset use the same offset. Only new `(version, subset)` pairs copy points. When no set wraps, the send costs under 1 µs.
- The galaxy sprite is the whole 128 px image box-filtered 4× to 32×32. The vertex shader maps the same central sprite fraction as the CPU kernel cells. It draws a `(2r+1)` pixel billboard, so the two paths match in size and brightness. The fragment shader discards only sprite alpha below 0.02, so the soft halo stays visible.
- The particle pass writes to an RGBA16F offscreen texture with additive blending. The composite pass samples that texture over the full frame and adds the tone-mapped colour (`c / (1 + c)`) to the target with `One/One` blending.
- The FPS overlay is a rounded pill sized from its text. The particle shader masks the full panel rectangle and the full pill rectangle from shared layout helpers, so the mask cannot drift from the UI.
- The prototype uses the Mac host post-pass callback `blood_mac_set_post_pass`. The type is pinned to the Blood 0.0.19 `pkg/ui/mac/ui_abi.h` ABI with a compile-time assertion in `ffi/gpu_mac.m`. Other targets use `ffi/gpu_stub.c`, which draws nothing, and `--bench` skips the GPU sections with a message.

## Limits of this evidence

- No measurement can show absolute optimality. These numbers are measured lower bounds for this pipeline on this machine.
- Frame times vary with CPU frequency, GPU frequency, and background load. The benchmark prints p50, p95, p99, and minimum for each stage.
- Vertex and fragment time are not separated with Metal timestamps. The benchmark prints the full command-buffer GPU time as `gpu-pass` for each sweep point, and the frame time includes it. On the shared host the GPU timestamps varied with host contention, so they are only reliable during an idle run.
