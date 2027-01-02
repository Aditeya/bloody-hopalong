// Metal GPU particle renderer for bloody-hopalong.
// Draws point-primitive particles in a post pass on the pkg/ui Metal target,
// porting particle.wgsl (storage-buffer orbit points + set metadata + additive galaxy sprite).
// Orbit points live in one persistent shared buffer; only sets whose baked orbit changed are copied.
// Particles accumulate linear light into an RGBA16F offscreen texture (full resolution up to 2M
// particles, half above 2M, quarter above 4M), then a composite pass upsamples it and applies the
// shared tone curve c/(1+c) into the target (which is an sRGB attachment).
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdatomic.h>

// Pinned to Blood 0.0.19 pkg/ui/mac/ui_abi.h:
//   void blood_mac_set_post_pass(uint64_t host, UiMetalPostPassFn fn, void *ctx);
typedef void (*UiMetalPostPassFn)(void *ctx, void *mtl_device, void *mtl_cmd_buf,
                                  void *mtl_target_tex, uint32_t w_pt, uint32_t h_pt, float scale);
extern void blood_mac_set_post_pass(uint64_t host, UiMetalPostPassFn fn, void *ctx);
static void (*const kPostPassAbiCheck)(uint64_t, UiMetalPostPassFn, void *) = blood_mac_set_post_pass;
_Static_assert(sizeof(UiMetalPostPassFn) == sizeof(void (*)(void)), "post-pass callback ABI changed");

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
    float params[4];         // x = fog density (shader); w = scale / factor (host mask scale)
    float panel_rect[4];     // x0, y0, x1, y1 in points; inactive when x1 <= x0
    float fps_rect[4];       // x0, y0, x1, y1 in points; inactive when x1 <= x0
    float quad[4];           // x/y = sampled sprite UV fraction, z/w = NDC span (host metadata)
    float point[4];          // x/y = UV fraction, z = vertical ratio, w = point size in accum px
    float uv_rect[4];        // xy = point_coord to UV scale, zw = UV bias (computed on the host)
    float limits[4];         // x = 1 / params.w (mask scale), y/z = allowed point_coord y range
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
    "    float4 quad;\n"
    "    float4 point;\n"
    "    float4 uv_rect;\n"
    "    float4 limits;\n"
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
    "    float point_size [[point_size]];\n"
    "    float3 tint;\n"
    "};\n"
    "\n"
    "struct COut {\n"
    "    float4 clip_pos [[position]];\n"
    "    float2 uv;\n"
    "};\n"
    "\n"
    "constant float2 QUAD[4] = {\n"
    "    float2(-0.5, -0.5), float2(0.5, -0.5), float2(-0.5, 0.5), float2(0.5, 0.5)\n"
    "};\n"
    "\n"
    "vertex VOut vs_main(uint vid [[vertex_id]],\n"
    "                    constant Uniforms &u [[buffer(0)]],\n"
    "                    device const float2 *orbit [[buffer(1)]],\n"
    "                    device const HopMeta *meta [[buffer(2)]]) {\n"
    "    VOut out;\n"
    "    HopMeta md = meta[0];\n"
    "    float2 point = orbit[md.orbit_offset + vid];\n"
    "    float rx = point.x * md.cos_rotation - point.y * md.sin_rotation;\n"
    "    float ry = point.x * md.sin_rotation + point.y * md.cos_rotation;\n"
    "    float3 world_pos = float3(rx, ry, md.z_position);\n"
    "    float4 clip_center = u.view_proj * float4(world_pos, 1.0);\n"
    "    float3 d = world_pos - u.camera_sprite.xyz;\n"
    "    // Fast distance: bit-hack inverse square root with two Newton steps (~1e-5 relative).\n"
    "    // Replaces Metal's length() on this per-vertex hot path; fog stays visually identical.\n"
    "    float d2 = max(dot(d, d), 1e-6);\n"
    "    float yq = as_type<float>(0x5f3759dfu - (as_type<uint>(d2) >> 1));\n"
    "    yq = yq * (1.5 - 0.5 * d2 * yq * yq);\n"
    "    yq = yq * (1.5 - 0.5 * d2 * yq * yq);\n"
    "    float fog = exp(-u.params.x * (d2 * yq));\n"
    "    // Metadata carries linear light times exposure and the wrap fade in alpha.\n"
    "    float fade = fog * md.color.a;\n"
    "    out.tint = md.color.rgb * fade;\n"
    "    out.point_size = u.point.w;\n"
    "    if (clip_center.w <= 0.0001 || fade * 1.5 < 0.002) {\n"
    "        out.clip_pos = float4(2.0, 2.0, 2.0, 1.0);\n"
    "        return out;\n"
    "    }\n"
    "    out.clip_pos = clip_center;\n"
    "    return out;\n"
    "}\n"
    "\n"
    "fragment float4 fs_main(VOut in [[stage_in]],\n"
    "                        float2 pc [[point_coord]],\n"
    "                        constant Uniforms &u [[buffer(0)]],\n"
    "                        texture2d<float> sprite [[texture(0)]],\n"
    "                        sampler samp [[sampler(0)]]) {\n"
    "    float2 pt = in.clip_pos.xy * u.limits.x;\n"
    "    float4 pr = u.panel_rect;\n"
    "    if (pr.z > pr.x && pt.x >= pr.x && pt.x <= pr.z && pt.y >= pr.y && pt.y <= pr.w) discard_fragment();\n"
    "    float4 fr = u.fps_rect;\n"
    "    if (fr.z > fr.x && pt.x >= fr.x && pt.x <= fr.z && pt.y >= fr.y && pt.y <= fr.w) discard_fragment();\n"
    "    if (pc.y < u.limits.y || pc.y > u.limits.z) discard_fragment();\n"
    "    float2 uv = u.uv_rect.zw + pc * u.uv_rect.xy;\n"
    "    float4 tex_color = sprite.sample(samp, uv);\n"
    "    if (tex_color.a < 0.02) discard_fragment();\n"
    "    // Sprite channels hold the same luminance, so rgb * a == a * a; saves two multiplies.\n"
    "    return float4(in.tint * (tex_color.a * tex_color.a), 1.0);\n"
    "}\n"
    "\n"
    "vertex COut vs_composite(uint vid [[vertex_id]]) {\n"
    "    COut out;\n"
    "    float2 pos = QUAD[vid] * 2.0;\n"
    "    out.clip_pos = float4(pos, 0.0, 1.0);\n"
    "    out.uv = float2((pos.x + 1.0) * 0.5, (1.0 - pos.y) * 0.5);\n"
    "    return out;\n"
    "}\n"
    "\n"
    "fragment float4 fs_composite(COut in [[stage_in]],\n"
    "                             texture2d<float> accum [[texture(0)]],\n"
    "                             sampler samp [[sampler(0)]]) {\n"
    "    float3 c = max(accum.sample(samp, in.uv).rgb, 0.0);\n"
    "    c = c / (1.0 + c);\n"
    "    return float4(c, 0.0);\n"
    "}\n"
    "";

typedef struct {
    pthread_mutex_t mu;
    id<MTLDevice> device;
    int enabled;
    id<MTLTexture> sprite_tex;
    id<MTLSamplerState> sampler;
    id<MTLLibrary> lib;
    id<MTLRenderPipelineState> pipeline;           // particles -> RGBA16Float accum
    id<MTLRenderPipelineState> composite_pipeline; // accum -> target (sRGB)
    id<MTLDevice> pipeline_device;
    MTLPixelFormat composite_format;
    id<MTLTexture> accum;
    uint32_t accum_w, accum_h;
    id<MTLBuffer> orbit;      // persistent float2 buffer, cfg_sets * cfg_pps points
    id<MTLBuffer> meta;       // active metadata buffer for this frame
    id<MTLBuffer> meta_ring[4];
    uint32_t meta_cap[4];
    uint32_t meta_next;
    dispatch_group_t orbit_group; // completion group of frames that read `orbit`
    uint32_t cfg_sets;
    uint32_t cfg_pps;
    uint32_t total_particles;
    HopUniforms u;
    uint8_t *sprite_rgba;
    uint32_t sprite_w, sprite_h;
    id<MTLCounterSampleBuffer> counter_ring[16];
    uint32_t counter_next;
    int counter_ready;
    int counter_supported;
    int counter_on;
} HopGpu;

static HopGpu g = { .mu = PTHREAD_MUTEX_INITIALIZER };
static _Atomic uint64_t g_last_gpu_ns = 0;

static _Atomic uint64_t g_ctr_vertex_ns = 0;
static _Atomic uint64_t g_ctr_fragment_ns = 0;
static _Atomic uint64_t g_ctr_comp_v_ns = 0;
static _Atomic uint64_t g_ctr_comp_f_ns = 0;

static BOOL hop_ensure_counters(id<MTLDevice> device) {
    if (g.counter_ready) { return g.counter_supported != 0; }
    g.counter_ready = 1;
    g.counter_supported = 0;
    if (![device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) { return NO; }
    id<MTLCounterSet> set = nil;
    for (id<MTLCounterSet> cs in device.counterSets) {
        if ([cs.name isEqualToString:MTLCommonCounterSetTimestamp]) { set = cs; break; }
    }
    if (!set) { return NO; }
    for (int i = 0; i < 16; i++) {
        MTLCounterSampleBufferDescriptor *d = [MTLCounterSampleBufferDescriptor new];
        d.counterSet = set;
        d.storageMode = MTLStorageModeShared;
        d.sampleCount = 8;
        NSError *err = nil;
        g.counter_ring[i] = [device newCounterSampleBufferWithDescriptor:d error:&err];
        if (!g.counter_ring[i]) { fprintf(stderr, "hopalong gpu: sample buffer error: %s\n", err ? err.localizedDescription.UTF8String : "?"); return NO; }
    }
    g.counter_supported = 1;
    return YES;
}

uint64_t hopalong_gpu_counter_ns(int32_t which) {
    switch (which) {
        case 0: return atomic_load(&g_ctr_vertex_ns);
        case 1: return atomic_load(&g_ctr_fragment_ns);
        case 2: return atomic_load(&g_ctr_comp_v_ns);
        default: return atomic_load(&g_ctr_comp_f_ns);
    }
}

int32_t hopalong_gpu_set_counters(int32_t on) {
    g.counter_on = on != 0 ? 1 : 0;
    if (!g.counter_on) { return 0; }
    id<MTLDevice> device = g.device ? g.device : MTLCreateSystemDefaultDevice();
    if (!device) { return 0; }
    return hop_ensure_counters(device) ? 1 : 0;
}


static BOOL hop_build_particles(id<MTLDevice> device) {
    if (g.lib && g.pipeline && g.pipeline_device == device) { return YES; }
    NSError *err = nil;
    NSString *src = [NSString stringWithUTF8String:kShader];
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil error:&err];
    if (!lib) {
        fprintf(stderr, "hopalong gpu: shader error: %s\n", err ? err.localizedDescription.UTF8String : "?");
        return NO;
    }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"vs_main"];
    pd.fragmentFunction = [lib newFunctionWithName:@"fs_main"];
    MTLRenderPipelineColorAttachmentDescriptor *ca = pd.colorAttachments[0];
    ca.pixelFormat = MTLPixelFormatRGBA16Float;
    ca.blendingEnabled = YES;
    ca.sourceRGBBlendFactor = MTLBlendFactorOne;
    ca.destinationRGBBlendFactor = MTLBlendFactorOne;
    ca.rgbBlendOperation = MTLBlendOperationAdd;
    ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
    ca.destinationAlphaBlendFactor = MTLBlendFactorOne;
    ca.alphaBlendOperation = MTLBlendOperationAdd;
    ca.writeMask = MTLColorWriteMaskAll;
    id<MTLRenderPipelineState> pipe = [device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pipe) {
        fprintf(stderr, "hopalong gpu: pipeline error: %s\n", err ? err.localizedDescription.UTF8String : "?");
        return NO;
    }
    g.lib = lib;
    g.pipeline = pipe;
    g.composite_pipeline = nil;
    g.pipeline_device = device;
    return YES;
}

static BOOL hop_build_composite(id<MTLDevice> device, MTLPixelFormat fmt) {
    if (!hop_build_particles(device)) { return NO; }
    if (g.composite_pipeline && g.composite_format == fmt) { return YES; }
    NSError *err = nil;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [g.lib newFunctionWithName:@"vs_composite"];
    pd.fragmentFunction = [g.lib newFunctionWithName:@"fs_composite"];
    MTLRenderPipelineColorAttachmentDescriptor *ca = pd.colorAttachments[0];
    ca.pixelFormat = fmt;
    ca.blendingEnabled = YES;
    ca.sourceRGBBlendFactor = MTLBlendFactorOne;
    ca.destinationRGBBlendFactor = MTLBlendFactorOne;
    ca.rgbBlendOperation = MTLBlendOperationAdd;
    ca.sourceAlphaBlendFactor = MTLBlendFactorZero;
    ca.destinationAlphaBlendFactor = MTLBlendFactorOne;
    ca.alphaBlendOperation = MTLBlendOperationAdd;
    ca.writeMask = MTLColorWriteMaskAll;
    id<MTLRenderPipelineState> pipe = [device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pipe) {
        fprintf(stderr, "hopalong gpu: composite pipeline error: %s\n", err ? err.localizedDescription.UTF8String : "?");
        return NO;
    }
    g.composite_pipeline = pipe;
    g.composite_format = fmt;
    return YES;
}

// Adaptive accumulation resolution: half above 2M, quarter above 4M, so dense frames
// (2.45M and 5M particles) stay under the 16.7 ms 60 Hz budget.
static uint32_t hop_accum_factor(uint32_t total_particles) {
    if (total_particles > 4000000u) { return 4u; }
    if (total_particles > 2000000u) { return 2u; }
    return 1u;
}

int32_t hopalong_gpu_accum_scale(uint64_t particles) {
    if (particles > 0xffffffffu) { return 4; }
    return (int32_t)hop_accum_factor((uint32_t)particles);
}

static void hopalong_post_pass(void *ctx, void *mtl_device, void *mtl_cmd_buf,
                               void *mtl_target_tex, uint32_t w_pt, uint32_t h_pt, float scale) {
    (void)ctx; (void)w_pt; (void)h_pt;
    pthread_mutex_lock(&g.mu);
    if (!g.device && mtl_device) {
        g.device = (__bridge id<MTLDevice>)mtl_device;
    }
    if (!g.enabled || !g.orbit || !g.meta || g.cfg_sets == 0u || g.cfg_pps == 0u) {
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
    if (!hop_build_composite(device, target.pixelFormat)) {
        pthread_mutex_unlock(&g.mu);
        return;
    }
    NSUInteger tw = target.width, th = target.height;
    if (tw == 0u || th == 0u) { pthread_mutex_unlock(&g.mu); return; }
    uint32_t factor = hop_accum_factor(g.total_particles);
    uint32_t aw = ((uint32_t)tw + factor - 1u) / factor;
    uint32_t ah = ((uint32_t)th + factor - 1u) / factor;
    if (aw == 0u || ah == 0u) { pthread_mutex_unlock(&g.mu); return; }
    if (!g.accum || g.accum_w != aw || g.accum_h != ah) {
        MTLTextureDescriptor *ad = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:aw height:ah mipmapped:NO];
        ad.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        ad.storageMode = MTLStorageModePrivate;
        g.accum = [device newTextureWithDescriptor:ad];
        g.accum_w = aw;
        g.accum_h = ah;
    }
    if (!g.accum) { pthread_mutex_unlock(&g.mu); return; }
    HopUniforms u = g.u;
    u.params[3] = scale / (float)factor;
    // Match the CPU splat grid: (2r+1) physical pixels per particle, sampling the same
    // central sprite region as the CPU kernel cells.
    double particle_scale = (double)u.params[2];
    if (!(particle_scale > 0.0) || !isfinite(particle_scale)) { particle_scale = 1.0; }
    if (particle_scale < 0.5) { particle_scale = 0.5; }
    if (particle_scale > 2.0) { particle_scale = 2.0; }
    uint64_t ry = (uint64_t)llround((double)th * 0.00125 * particle_scale);
    if (ry < 1u) { ry = 1u; }
    double wide_base = (double)th * (16.0 / 9.0);
    uint64_t extra = 0u;
    if ((double)tw > wide_base) {
        extra = (uint64_t)llround(((double)tw - wide_base) * 0.00125 * particle_scale);
    }
    uint64_t rx = ry + extra;
    double span_px_x = (double)(2u * rx + 1u);
    double span_px_y = (double)(2u * ry + 1u);
    u.quad[0] = (float)(span_px_x * 100.0 / (double)tw);
    u.quad[1] = (float)(span_px_y * 100.0 / (double)th);
    u.quad[2] = (float)(2.0 * span_px_x / (double)tw);
    u.quad[3] = (float)(2.0 * span_px_y / (double)th);
    u.point[0] = u.quad[0];
    u.point[1] = u.quad[1];
    u.point[2] = (float)(span_px_y / span_px_x);
    double point_px = span_px_x / (double)factor;
    if (point_px < 1.0) { point_px = 1.0; }
    u.point[3] = (float)point_px;
    // Fragment-stage constants: UV transform, allowed point_coord y range, mask scale.
    double sx = (double)u.point[0];
    double sy = (double)u.point[1];
    double ratio = (double)u.point[2];
    double uv_sy = -(sy / ratio);
    u.uv_rect[0] = (float)sx;
    u.uv_rect[1] = (float)uv_sy;
    u.uv_rect[2] = (float)(0.5 - 0.5 * sx);
    u.uv_rect[3] = (float)(0.5 - 0.5 * uv_sy);
    if (ratio < 1.0) {
        u.limits[1] = (float)(0.5 - 0.5 * ratio);
        u.limits[2] = (float)(0.5 + 0.5 * ratio);
    } else {
        u.limits[1] = -1.0f;
        u.limits[2] = 2.0f;
    }
    u.limits[0] = 1.0f / u.params[3];
    u.limits[3] = 0.0f;

    // Pass 1: accumulate linear particle light into the half-float offscreen texture.
    MTLRenderPassDescriptor *rpd1 = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd1.colorAttachments[0].texture = g.accum;
    rpd1.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd1.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
    rpd1.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCounterSampleBuffer> csb = nil;
    if (g.counter_on && hop_ensure_counters(device)) {
        uint32_t cslot = g.counter_next;
        g.counter_next = (cslot + 1u) % 16u;
        csb = g.counter_ring[cslot];
        MTLRenderPassSampleBufferAttachmentDescriptor *a1 = rpd1.sampleBufferAttachments[0];
        a1.sampleBuffer = csb;
        a1.startOfVertexSampleIndex = 0;
        a1.endOfVertexSampleIndex = 1;
        a1.startOfFragmentSampleIndex = 2;
        a1.endOfFragmentSampleIndex = 3;
    }
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd1];
    if (enc) {
        [enc setRenderPipelineState:g.pipeline];
        [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
        [enc setVertexBuffer:g.orbit offset:0 atIndex:1];
        [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
        [enc setFragmentTexture:g.sprite_tex atIndex:0];
        [enc setFragmentSamplerState:g.sampler atIndex:0];
        for (uint32_t s = 0; s < g.cfg_sets; s++) {
            [enc setVertexBuffer:g.meta offset:(NSUInteger)s * sizeof(HopMeta) atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:g.cfg_pps];
        }
        [enc endEncoding];
    }

    // Pass 2: tone-map and composite onto the UI target without overwriting its pixels.
    MTLRenderPassDescriptor *rpd2 = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd2.colorAttachments[0].texture = target;
    rpd2.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rpd2.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (csb) {
        MTLRenderPassSampleBufferAttachmentDescriptor *a2 = rpd2.sampleBufferAttachments[0];
        a2.sampleBuffer = csb;
        a2.startOfVertexSampleIndex = 4;
        a2.endOfVertexSampleIndex = 5;
        a2.startOfFragmentSampleIndex = 6;
        a2.endOfFragmentSampleIndex = 7;
    }
    id<MTLRenderCommandEncoder> enc2 = [cb renderCommandEncoderWithDescriptor:rpd2];
    if (enc2) {
        [enc2 setRenderPipelineState:g.composite_pipeline];
        [enc2 setFragmentTexture:g.accum atIndex:0];
        [enc2 setFragmentSamplerState:g.sampler atIndex:0];
        [enc2 drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1];
        [enc2 endEncoding];
    }
    if (!g.orbit_group) { g.orbit_group = dispatch_group_create(); }
    if (g.orbit_group) {
        dispatch_group_t grp = g.orbit_group;
        dispatch_group_enter(grp);
        [cb addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull done) {
            double sec = done.GPUEndTime - done.GPUStartTime;
            if (sec > 0.0) { atomic_store(&g_last_gpu_ns, (uint64_t)(sec * 1e9)); }
            if (csb) {
                NSData *sdata = [csb resolveCounterRange:NSMakeRange(0, 8)];
                if (sdata && sdata.length >= 8u * sizeof(MTLCounterResultTimestamp)) {
                    const MTLCounterResultTimestamp *ts = (const MTLCounterResultTimestamp *)sdata.bytes;
                    uint64_t tv = ts[1].timestamp - ts[0].timestamp;
                    uint64_t tf = ts[3].timestamp - ts[2].timestamp;
                    uint64_t cv = ts[5].timestamp - ts[4].timestamp;
                    uint64_t cf = ts[7].timestamp - ts[6].timestamp;
                    atomic_store(&g_ctr_vertex_ns, tv);
                    atomic_store(&g_ctr_fragment_ns, tf);
                    atomic_store(&g_ctr_comp_v_ns, cv);
                    atomic_store(&g_ctr_comp_f_ns, cf);
                }
            }
            dispatch_group_leave(grp);
        }];
    }
    pthread_mutex_unlock(&g.mu);
}

uint64_t hopalong_gpu_last_ns(void) {
    return atomic_load(&g_last_gpu_ns);
}

int32_t hopalong_gpu_available(void) {
    return MTLCreateSystemDefaultDevice() != nil ? 1 : 0;
}

int32_t hopalong_gpu_prewarm(void) {
    pthread_mutex_lock(&g.mu);
    id<MTLDevice> device = g.device;
    if (!device) { device = MTLCreateSystemDefaultDevice(); }
    int ok = 0;
    if (device) {
        if (!g.device) { g.device = device; }
        // Compile the shader library and both pipelines before the first visible frame.
        if (hop_build_particles(device) && hop_build_composite(device, MTLPixelFormatBGRA8Unorm_sRGB)) {
            ok = 1;
        }
    }
    pthread_mutex_unlock(&g.mu);
    return ok;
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
    (void)hop_build_particles(device);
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
                           float sprite_size, float fog_density, float particle_scale,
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
    uint32_t slot = g.meta_next;
    id<MTLBuffer> mb = g.meta_ring[slot];
    if (!mb || g.meta_cap[slot] < meta_bytes) {
        size_t cap = meta_bytes < 4096u ? 4096u : meta_bytes;
        mb = [device newBufferWithLength:cap options:MTLResourceStorageModeShared];
        if (!mb) { pthread_mutex_unlock(&g.mu); return 0; }
        g.meta_ring[slot] = mb;
        g.meta_cap[slot] = (uint32_t)cap;
    }
    g.meta_next = (slot + 1u) % 4u;
    g.meta = mb;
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
    g.u.params[2] = particle_scale;
    g.u.params[3] = 1.0f;
    for (int i = 0; i < 4; i++) {
        g.u.panel_rect[i] = panel_rect[i];
        g.u.fps_rect[i] = fps_rect[i];
    }
    pthread_mutex_unlock(&g.mu);
    return 1;
}
