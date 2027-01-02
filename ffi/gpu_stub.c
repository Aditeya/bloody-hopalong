/* Platform stub: the Metal GPU particle prototype is macOS only. */
#include <stdint.h>
int32_t hopalong_gpu_available(void) { return 0; }
int32_t hopalong_gpu_prewarm(void) { return 0; }
int32_t hopalong_gpu_accum_scale(uint64_t particles) { (void)particles; return 1; }
uint64_t hopalong_gpu_last_ns(void) { return 0u; }
int32_t hopalong_gpu_attach(uint64_t host, int32_t on) { (void)host; (void)on; return 0; }
int32_t hopalong_gpu_set_sprite(const uint8_t *rgba, uint64_t len, uint64_t w, uint64_t h) { (void)rgba; (void)len; (void)w; (void)h; return 0; }
int32_t hopalong_gpu_configure(uint64_t sets, uint64_t points_per_subset) { (void)sets; (void)points_per_subset; return 0; }
int32_t hopalong_gpu_set_points(uint64_t set_index, const float *points, uint64_t len, uint64_t points_per_subset) {
    (void)set_index; (void)points; (void)len; (void)points_per_subset; return 0;
}
int32_t hopalong_gpu_frame(const float *meta, uint64_t meta_len,
                           const float *view_proj, uint64_t vp_len,
                           const float *camera, uint64_t cam_len,
                           float sprite_size, float fog_density, float particle_scale,
                           const float *panel_rect, uint64_t panel_len,
                           const float *fps_rect, uint64_t fps_len,
                           int32_t enabled) {
    (void)meta; (void)meta_len; (void)view_proj; (void)vp_len; (void)camera; (void)cam_len;
    (void)sprite_size; (void)fog_density; (void)particle_scale; (void)panel_rect; (void)panel_len;
    (void)fps_rect; (void)fps_len; (void)enabled; return 0;
}

int32_t hopalong_gpu_set_counters(int32_t on) { (void)on; return 0; }
uint64_t hopalong_gpu_counter_ns(int32_t which) { (void)which; return 0u; }
