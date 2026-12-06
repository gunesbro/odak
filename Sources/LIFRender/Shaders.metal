#include <metal_stdlib>
using namespace metal;

// Maximum number of channels composited in one pass. Must match CompositeRenderer.maxChannels.
constant constexpr uint kMaxChannels = 8;

// Per-channel uniforms. Layout MUST stay identical to `ChannelUniform` in CompositeRenderer.swift:
//   offset  0: float4 colorMin   (xyz = additive colour 0...1, w = min in raw sample units)
//   offset 16: float  maxV       (max in raw sample units, always > min)
//   offset 20: float  invGamma   (1 / gamma)
//   offset 24: float  sampleScale(255 for r8Unorm, 65535 for r16Unorm: normalised read -> raw sample)
//   offset 28: uint   visible    (0 or 1)
// stride 32, alignment 16.
struct ChannelUniform {
    float4 colorMin;
    float  maxV;
    float  invGamma;
    float  sampleScale;
    uint   visible;
};

// Layout MUST stay identical to `CompositeParams` in CompositeRenderer.swift (4 x 4 bytes).
struct CompositeParams {
    uint channelCount;
    uint srcWidth;
    uint srcHeight;
    uint pad;
};

// Additively composites up to kMaxChannels single-channel textures into an rgba8Unorm target.
// The target may be larger than the sources (nearest-neighbour upscale by integer coordinate mapping).
kernel void composite_channels(array<texture2d<float, access::read>, kMaxChannels> sources [[texture(0)]],
                               texture2d<float, access::write> target [[texture(kMaxChannels)]],
                               constant ChannelUniform *channels [[buffer(0)]],
                               constant CompositeParams &params [[buffer(1)]],
                               uint2 gid [[thread_position_in_grid]])
{
    const uint dstW = target.get_width();
    const uint dstH = target.get_height();
    if (gid.x >= dstW || gid.y >= dstH) {
        return;
    }
    const uint2 src = uint2(min(gid.x * params.srcWidth / dstW, params.srcWidth - 1),
                            min(gid.y * params.srcHeight / dstH, params.srcHeight - 1));

    float3 rgb = float3(0.0);
    const uint count = min(params.channelCount, kMaxChannels);
    for (uint i = 0; i < count; ++i) {
        const ChannelUniform ch = channels[i];
        if (ch.visible == 0) {
            continue;
        }
        const float s = sources[i].read(src).r * ch.sampleScale;
        const float minV = ch.colorMin.w;
        float v = clamp((s - minV) / (ch.maxV - minV), 0.0, 1.0);
        v = powr(v, ch.invGamma);
        rgb += v * ch.colorMin.xyz;
    }
    target.write(float4(clamp(rgb, 0.0, 1.0), 1.0), gid);
}
