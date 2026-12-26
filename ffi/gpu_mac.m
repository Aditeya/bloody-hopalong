// Metal GPU particle renderer for bloody-hopalong.
// Draws 196k instanced billboard particles in a post pass on the pkg/ui Metal target,
// porting particle.wgsl (storage-buffer orbit points + set metadata + additive galaxy sprite).
// Orbit points live in one persistent shared buffer; only sets whose baked orbit changed are copied.
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

typedef void (*UiMetalPostPassFn)(void *ctx, void *mtl_device, void *mtl_cmd_buf,
                                  void *mtl_target_tex, uint32_t w_pt, uint32_t h_pt, float scale);
extern void blood_mac_set_post_pass(uint64_t host, UiMetalPostPassFn fn, void *ctx);

typedef struct {
    float z_position;
    float sin_rotation;
    float cos_rotation;
    uint32_t orbit_offset;
    float color[4];
} HopMeta;

typedef struct {
    float view_proj[16];
    float camera_sprite[4];  // xyz = camera position, w = sprite size
    float params[4];         // x = fog density, y = points per subset, z/w unused, w = scale at draw
    float panel_rect[4];     // x0, y0, x1, y1 in points; inactive when x1 <= x0
    float fps_rect[4];       // x0, y0, x1, y1 in points; inactive when x1 <= x0
} HopUniforms;

static const char *kShader =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "\n"
    "struct Uniforms {\n"
    "    float4x4 view_proj;\n"
    "    float4 camera_sprite;\n"
    "    float4 params;\n"
    "    float4 panel_rect;\n"
    "    float4 fps_rect;\n"
    "};\n"
    "\n"
    "struct HopMeta {\n"
    "    float z_position;\n"
    "    float sin_rotation;\n"
    "    float cos_rotation;\n"
    "    uint orbit_offset;\n"
    "    float4 color;\n"
    "};\n"
    "\n"
    "struct VOut {\n"
    "    float4 clip_pos [[position]];\n"
    "    float2 uv;\n"
    "    float4 color;\n"
    "    float fog;\n"
    "};\n"
    "\n"
    "constant float2 QUAD[4] = {\n"
    "    float2(-0.5, -0.5), float2(0.5, -0.5), float2(-0.5, 0.5), float2(0.5, 0.5)\n"
    "};\n"
    "\n"
    "vertex VOut vs_main(uint vid [[vertex_id]],\n"
    "                    uint iid [[instance_id]],\n"
    "                    constant Uniforms &u [[buffer(0)]],\n"
    "                    device const float2 *orbit [[buffer(1)]],\n"
    "                    device const HopMeta *meta [[buffer(2)]]) {\n"
    "    VOut out;\n"
    "    uint pps = uint(u.params.y + 0.5);\n"
    "    uint set_idx = iid / pps;\n"
    "    uint point_idx = iid % pps;\n"
    "    HopMeta md = meta[set_idx];\n"
    "    float2 point = orbit[md.orbit_offset + point_idx];\n"
    "    float rx = point.x * md.cos_rotation - point.y * md.sin_rotation;\n"
    "    float ry = point.x * md.sin_rotation + point.y * md.cos_rotation;\n"
    "    float3 world_pos = float3(rx, ry, md.z_position);\n"
    "    float4 clip_center = u.view_proj * float4(world_pos, 1.0);\n"
    "    float2 qp = QUAD[vid];\n"
    "    float2 offset = qp * u.camera_sprite.w * clip_center.w * 0.004 * 0.25;\n"
    "    out.clip_pos = float4(clip_center.xy + offset, clip_center.z, clip_center.w);\n"
    "    out.uv = qp + float2(0.5, 0.5);\n"
    "    out.color = md.color;\n"
    "    float3 d = world_pos - u.camera_sprite.xyz;\n"
    "    float dist = length(d);\n"
    "    out.fog = exp(-u.params.x * dist);\n"
    "    return out;\n"
    "}\n"
    "\n"
    "fragment float4 fs_main(VOut in [[stage_in]],\n"
    "                        constant Uniforms &u [[buffer(0)]],\n"
    "                        texture2d<float> sprite [[texture(0)]],\n"
    "                        sampler samp [[sampler(0)]]) {\n"
    "    float2 pt = in.clip_pos.xy / u.params.w;\n"
    "    float4 pr = u.panel_rect;\n"
    "    if (pr.z > pr.x && pt.x >= pr.x && pt.x <= pr.z && pt.y >= pr.y && pt.y <= pr.w) discard_fragment();\n"
    "    float4 fr = u.fps_rect;\n"
    "    if (fr.z > fr.x && pt.x >= fr.x && pt.x <= fr.z && pt.y >= fr.y && pt.y <= fr.w) discard_fragment();\n"
    "    float4 tex_color = sprite.sample(samp, in.uv);\n"
    "    if (tex_color.a < 0.2) discard_fragment();\n"
    "    return float4(tex_color.rgb * tex_color.a * in.color.rgb * in.fog * 1.5, 1.0);\n"
    "}\n"
    "";

typedef struct {
    pthread_mutex_t mu;
    id<MTLDevice> device;
    int enabled;
    id<MTLTexture> sprite_tex;
    id<MTLSamplerState> sampler;
    id<MTLRenderPipelineState> pipeline;
    id<MTLBuffer> orbit;      // persistent float2 buffer, cfg_sets * cfg_pps points
    id<MTLBuffer> meta;       // per-frame metadata copy
    dispatch_group_t orbit_group; // completion group of frames that read `orbit`
    uint32_t cfg_sets;
    uint32_t cfg_pps;
    uint32_t total_particles;
    HopUniforms u;
    uint8_t *sprite_rgba;
    uint32_t sprite_w, sprite_h;
} HopGpu;

static HopGpu g = { .mu = PTHREAD_MUTEX_INITIALIZER };

static void hopalong_post_pass(void *ctx, void *mtl_device, void *mtl_cmd_buf,
                               void *mtl_target_tex, uint32_t w_pt, uint32_t h_pt, float scale) {
    (void)ctx; (void)w_pt; (void)h_pt;
    pthread_mutex_lock(&g.mu);
    if (!g.device && mtl_device) {
        g.device = (__bridge id<MTLDevice>)mtl_device;
    }
    if (!g.enabled || !g.orbit || !g.meta || g.total_particles == 0u) {
        pthread_mutex_unlock(&g.mu);
        return;
    }
    id<MTLDevice> device = (__bridge id<MTLDevice>)mtl_device;
    id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)mtl_cmd_buf;
    id<MTLTexture> target = (__bridge id<MTLTexture>)mtl_target_tex;
    if (!device || !cb || !target) { pthread_mutex_unlock(&g.mu); return; }
    if (!g.sprite_tex && g.sprite_rgba) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:g.sprite_w height:g.sprite_h mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        g.sprite_tex = [device newTextureWithDescriptor:td];
        if (g.sprite_tex) {
            [g.sprite_tex replaceRegion:MTLRegionMake2D(0, 0, g.sprite_w, g.sprite_h) mipmapLevel:0
                              withBytes:g.sprite_rgba bytesPerRow:(NSUInteger)g.sprite_w * 4u];
        }
    }
    if (!g.sampler) {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear;
        sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        g.sampler = [device newSamplerStateWithDescriptor:sd];
    }
    if (!g.pipeline) {
        NSError *err = nil;
        NSString *src = [NSString stringWithUTF8String:kShader];
        id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil error:&err];
        if (!lib) { fprintf(stderr, "hopalong gpu: shader error: %s\n", err ? err.localizedDescription.UTF8String : "?"); pthread_mutex_unlock(&g.mu); return; }
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"vs_main"];
        pd.fragmentFunction = [lib newFunctionWithName:@"fs_main"];
        MTLRenderPipelineColorAttachmentDescriptor *ca = pd.colorAttachments[0];
        ca.pixelFormat = target.pixelFormat;
        ca.blendingEnabled = YES;
        ca.sourceRGBBlendFactor = MTLBlendFactorOne;
        ca.destinationRGBBlendFactor = MTLBlendFactorOne;
        ca.rgbBlendOperation = MTLBlendOperationAdd;
        ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
        ca.destinationAlphaBlendFactor = MTLBlendFactorOne;
        ca.alphaBlendOperation = MTLBlendOperationAdd;
        ca.writeMask = MTLColorWriteMaskAll;
        g.pipeline = [device newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!g.pipeline) { fprintf(stderr, "hopalong gpu: pipeline error: %s\n", err ? err.localizedDescription.UTF8String : "?"); pthread_mutex_unlock(&g.mu); return; }
    }
    HopUniforms u = g.u;
    u.params[3] = scale;
    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd.colorAttachments[0].texture = target;
    rpd.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
    if (enc) {
        [enc setRenderPipelineState:g.pipeline];
        [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
        [enc setVertexBuffer:g.orbit offset:0 atIndex:1];
        [enc setVertexBuffer:g.meta offset:0 atIndex:2];
        [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
        [enc setFragmentTexture:g.sprite_tex atIndex:0];
        [enc setFragmentSamplerState:g.sampler atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:g.total_particles];
        [enc endEncoding];
        if (!g.orbit_group) { g.orbit_group = dispatch_group_create(); }
        if (g.orbit_group) {
            dispatch_group_t grp = g.orbit_group;
            dispatch_group_enter(grp);
            [cb addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull done) {
                (void)done;
                dispatch_group_leave(grp);
            }];
        }
    }
    pthread_mutex_unlock(&g.mu);
}

int32_t hopalong_gpu_available(void) {
    return MTLCreateSystemDefaultDevice() != nil ? 1 : 0;
}

int32_t hopalong_gpu_attach(uint64_t host, int32_t on) {
    if (host == 0u) return 0;
    blood_mac_set_post_pass(host, on != 0 ? hopalong_post_pass : NULL, NULL);
    return 1;
}

int32_t hopalong_gpu_set_sprite(const uint8_t *rgba, uint64_t len, uint64_t w, uint64_t h) {
    if (!rgba || w == 0u || h == 0u || len < w * h * 4u) return 0;
    pthread_mutex_lock(&g.mu);
    free(g.sprite_rgba);
    g.sprite_rgba = NULL;
    g.sprite_tex = nil;
    g.sprite_w = 0;
    g.sprite_h = 0;
    size_t n = (size_t)(w * h * 4u);
    uint8_t *buf = (uint8_t *)malloc(n);
    if (buf) {
        memcpy(buf, rgba, n);
        g.sprite_rgba = buf;
        g.sprite_w = (uint32_t)w;
        g.sprite_h = (uint32_t)h;
    }
    pthread_mutex_unlock(&g.mu);
    return buf ? 1 : 0;
}

int32_t hopalong_gpu_configure(uint64_t sets, uint64_t points_per_subset) {
    if (sets == 0u || points_per_subset == 0u || sets > 4096u || points_per_subset > 1000000u) return 0;
    pthread_mutex_lock(&g.mu);
    id<MTLDevice> device = g.device;
    if (!device) { pthread_mutex_unlock(&g.mu); return 2; }
    if (g.orbit && g.cfg_sets == (uint32_t)sets && g.cfg_pps == (uint32_t)points_per_subset) {
        pthread_mutex_unlock(&g.mu);
        return 1;
    }
    size_t bytes = (size_t)sets * (size_t)points_per_subset * 8u;
    id<MTLBuffer> nb = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    if (!nb) { pthread_mutex_unlock(&g.mu); return 0; }
    memset(nb.contents, 0, bytes);
    g.orbit = nb;
    g.cfg_sets = (uint32_t)sets;
    g.cfg_pps = (uint32_t)points_per_subset;
    g.total_particles = (uint32_t)(sets * points_per_subset);
    pthread_mutex_unlock(&g.mu);
    return 1;
}

int32_t hopalong_gpu_set_points(uint64_t set_index, const float *points, uint64_t len, uint64_t points_per_subset) {
    pthread_mutex_lock(&g.mu);
    if (!g.orbit || set_index >= g.cfg_sets || points_per_subset != g.cfg_pps || len < g.cfg_pps * 2u || !points) {
        pthread_mutex_unlock(&g.mu);
        return 0;
    }
    // Wait for frames that still read this buffer before the copy (set updates are rare).
    if (g.orbit_group) { dispatch_group_wait(g.orbit_group, DISPATCH_TIME_FOREVER); }
    uint8_t *dst = (uint8_t *)g.orbit.contents + set_index * (size_t)g.cfg_pps * 8u;
    memcpy(dst, points, (size_t)g.cfg_pps * 8u);
    pthread_mutex_unlock(&g.mu);
    return 1;
}

int32_t hopalong_gpu_frame(const float *meta, uint64_t meta_len,
                           const float *view_proj, uint64_t vp_len,
                           const float *camera, uint64_t cam_len,
                           float sprite_size, float fog_density,
                           const float *panel_rect, uint64_t panel_len,
                           const float *fps_rect, uint64_t fps_len,
                           int32_t enabled) {
    pthread_mutex_lock(&g.mu);
    g.enabled = 0;
    if (enabled == 0) { pthread_mutex_unlock(&g.mu); return 1; }
    if (!view_proj || vp_len < 16u || !camera || cam_len < 3u || !meta || meta_len < 8u
        || !panel_rect || panel_len < 4u || !fps_rect || fps_len < 4u) {
        pthread_mutex_unlock(&g.mu);
        return 0;
    }
    size_t meta_sets = (size_t)(meta_len / 8u);
    id<MTLDevice> device = g.device;
    if (!device || !g.orbit || meta_sets == 0u || meta_sets != (size_t)g.cfg_sets) {
        pthread_mutex_unlock(&g.mu);
        return 0;
    }
    size_t total_points = (size_t)g.cfg_sets * (size_t)g.cfg_pps;
    for (size_t i = 0; i < meta_sets; i++) {
        const float *m = meta + i * 8u;
        size_t off = (size_t)(m[3] + 0.5f);
        if (off > total_points || total_points - off < (size_t)g.cfg_pps) {
            pthread_mutex_unlock(&g.mu);
            return 0;
        }
    }
    size_t meta_bytes = meta_sets * sizeof(HopMeta);
    id<MTLBuffer> mb = [device newBufferWithLength:meta_bytes options:MTLResourceStorageModeShared];
    if (!mb) { pthread_mutex_unlock(&g.mu); return 0; }
    HopMeta *hm = (HopMeta *)mb.contents;
    for (size_t i = 0; i < meta_sets; i++) {
        const float *m = meta + i * 8u;
        hm[i].z_position = m[0];
        hm[i].sin_rotation = m[1];
        hm[i].cos_rotation = m[2];
        hm[i].orbit_offset = (uint32_t)(m[3] + 0.5f);
        hm[i].color[0] = m[4];
        hm[i].color[1] = m[5];
        hm[i].color[2] = m[6];
        hm[i].color[3] = m[7];
    }
    g.meta = mb;
    float pps = (float)g.cfg_pps;
    g.total_particles = (uint32_t)((size_t)g.cfg_sets * (size_t)g.cfg_pps);
    g.enabled = 1;
    for (int i = 0; i < 16; i++) {
        g.u.view_proj[i] = view_proj[i];
    }
    g.u.camera_sprite[0] = camera[0];
    g.u.camera_sprite[1] = camera[1];
    g.u.camera_sprite[2] = camera[2];
    g.u.camera_sprite[3] = sprite_size;
    g.u.params[0] = fog_density;
    g.u.params[1] = pps;
    g.u.params[2] = 0.0f;
    g.u.params[3] = 1.0f;
    for (int i = 0; i < 4; i++) {
        g.u.panel_rect[i] = panel_rect[i];
        g.u.fps_rect[i] = fps_rect[i];
    }
    pthread_mutex_unlock(&g.mu);
    return 1;
}
