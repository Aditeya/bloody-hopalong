# Performance

## Scope and setup

- Target: one app frame at 1280×720 points on a 2× display. That is 2560×1440 device pixels and 14,745,600 bytes per RGBA8 frame.
- Default scene: 196,000 particles (7 levels × 7 subsets × 4000 points).
- Baseline: 13.4 ms per frame (240 frames in 3.2 s, headless scripted run, before the parallel renderer).
- Machine: Apple silicon Mac, 10 workers (8 performance cores and 2 efficiency cores), Blood 0.0.19 release build, headless Metal host.
- Command: `blood build && ./bloody_hopalong --bench`. The benchmark prints the median and the minimum of 41 samples for each stage.

## Result

Four runs of the benchmark (the numbers vary with CPU frequency and background load):

| Stage | Median (µs) | Minimum (µs) | Note |
|-------|-------------|--------------|------|
| Render (project + splat) | 1540–2580 | 1210–1730 | 196,000 particles, 10 workers |
| Clear only (no particles) | 140–170 | 120–135 | 14.7 MB of 16-byte stores |
| Upload (`replace_image`) | 920–1420 | 900–1140 | 14.7 MB into a Metal texture |
| Present (UI frame) | 1240–1920 | 1130–1280 | host GPU draw and fence |
| Full frame | 4450–5320 | 3820–4210 | 2.5–3.0× median, 3.2–3.5× best |
| Floor frame (0 particles) | 2620–3750 | 2500–2930 | 3.6–5.1× best possible |

- Write bandwidth: 78–82 GB/s for a 64 MiB fill with 16-byte stores on all workers.
- Scripted 240-frame headless run: 3.2 s before, 1.6–1.9 s after. The run includes process startup and the host script.

## Changes that gave the speedup

1. Projection phase: 10 workers project the 49 particle sets into flat splat records. Each particle is projected one time.
2. Splat phase: the frame splits into 20 horizontal bands. Workers clear and splat their bands at the same time. Each particle makes 9 clamped byte taps.
3. The fog lookup table is built only when the fog density changes.
4. The UI scene is not rebuilt when only the frame texture changes. The loop presents the same scene with the new texture.
5. The poll wait adapts to the last frame time, so a slow frame does not add a 6 ms sleep.
6. The rasterizer adds splats directly to the 8-bit sRGB frame. It has no float buffer and no tone-map pass.

## Why a 1000× gain is not possible

The 1000× target is 13.4 µs per frame, or about 74,600 frames per second.

- Memory write bound: one 14.7 MB frame in 13.4 µs needs 1100 GB/s. Measured byte-store bandwidth is 78–82 GB/s, 13–14× lower. This count covers one write of the frame only. The upload and the present add more memory traffic.
- Per particle bound: 13.4 µs / 196,000 particles = 68 ps per particle. At 3.5 GHz, that is 0.24 cycles per particle. To read only the 8-byte orbit points (1.57 MB) in 13.4 µs needs 117 GB/s.
- Per pixel bound: 3.69M pixels in 13.4 µs = 275 pixels per nanosecond.
- Measured pipeline floor: a frame with zero particles costs 2.6–3.7 ms (clear, upload, present, and loop). The best possible speedup for this pipeline is 3.6–5.1×.
- Display bound: a 60 Hz display shows one frame each 16.7 ms. The 4.5–5.3 ms frame is already below that time.

## The remaining floor

With the GPU prototype the fastest frame is about 1.3–1.45 ms: GPU send (~0.003 ms) + UI present (~1.3 ms). The present call is inside the `pkg/ui` host and is required for each new frame. A present with no particles measured 1.2–1.9 ms. Even a no-op frame is 90–140× above the 13.4 µs target, before any particle work or the 16.7 ms display period.

For the CPU path:

- Full frame = floor frame (2.6–3.7 ms) + particle render (1.5–2.2 ms).
- The floor has these parts:
  - Upload: 0.9–1.4 ms to copy 14.7 MB into a Metal texture ring.
  - Present: 1.2–1.3 ms for the host GPU draw and fence.
  - Clear: 0.14–0.17 ms.
  - Loop and scene step: the rest.
- The upload and the present are calls inside the `pkg/ui` host. The app cannot show a new frame without them.
- The renderer has two parallel phases across 10 workers. Projection does about 30 floating-point operations per particle. The splat does 9 byte taps per particle (1.76M taps per frame).
- The single-thread renderer took 9.3 ms. The two-phase parallel renderer takes 1.5–2.2 ms, about 5–6× faster on 10 workers.
- The remaining slack in the renderer is about 1 ms. The floor is larger than the renderer.

## GPU prototype

The prototype (`./bloody_hopalong --bench` prints `gpu send` and `gpu full frame`) draws the particles in a Metal post pass on the `pkg/ui` target texture. It ports `particle.wgsl`: 196,000 instanced billboards, storage buffers for orbit points and set metadata, exponential fog, and additive texture reads of the galaxy sprite.

| Stage | Median (µs) | Minimum (µs) |
|-------|-------------|--------------|
| GPU send (metadata + uniforms; orbit points only when a set wraps) | 2–3 | 2 |
| GPU full frame (send + scene step + present), 196k particles | 1300–1450 | 1270–1350 |
| GPU full frame at max points (2,450,000 particles) | 12400–13500 | 12300–12900 |

- The GPU frame is 1300–1450 µs, 9.4–10.2× faster than the 13.4 ms baseline. That is about 3× faster than the parallel CPU frame (4100–4700 µs).
- Orbit points live in one persistent shared Metal buffer. Only sets whose baked orbit changed (`baked_version`) copy their points. The send costs 2–3 µs.
- At max points (50,000 points per subset = 2.45M particles) the GPU frame is 12.4–13.5 ms. That fits in the 16.7 ms period of a 60 Hz display.
- Crisp dots: the billboard uses 0.25× the original size (6.4×3.6 px at 2560×1440). The central 64 px of the 128 px sprite is box-filtered 4× to 16 px. The fragment shader discards sprite alpha below 0.2. This keeps the bright core and drops the wide faint halo that made the first port look blurry.
- The FPS overlay is a rounded pill. The GPU post pass masks particles only behind the pill rectangle, so the pill looks the same in CPU and GPU mode.
- The prototype uses the Mac host post-pass callback `blood_mac_set_post_pass` (declared in the `pkg/ui` Mac ABI header). Other targets use `ffi/gpu_stub.c`, which draws nothing.

## Limits of this evidence

- No measurement can show absolute optimality. These numbers are measured lower bounds for this pipeline on this machine.
- Frame times vary with CPU frequency and background load. The benchmark prints the median and the minimum.
