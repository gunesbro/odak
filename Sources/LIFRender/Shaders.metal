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
    uint flags;        // bit 0: clipping overlay
};

constant constexpr uint kFlagClippingOverlay = 1u;

// Clipping counters (`counters`, buffer 2; 2 * kMaxChannels + 2 uints), written only while the clipping overlay is
// on. Layout MUST match `CompositeRenderer.clipCounterCount` and its read-back:
//   [0 ..< kMaxChannels]                output pixels whose sample is below min, per channel slot
//   [kMaxChannels ..< 2 * kMaxChannels] output pixels whose sample is at or above max, per channel slot
//   [2 * kMaxChannels]                  pixels painted blue (some visible channel below min, none at/above max)
//   [2 * kMaxChannels + 1]              pixels painted red (some visible channel at or above max)

// Additively composites up to kMaxChannels single-channel textures into an rgba8Unorm target.
// The target may be larger than the sources (nearest-neighbour upscale by integer coordinate mapping).
//
// Clipping overlay (flags bit 0): for a visible channel, a sample below min paints the pixel blue (0,0,1) and a
// sample at or above max paints it red (1,0,0); the overlay replaces the composite colour, and red wins when one
// channel is below min and another at or above max. The same comparisons feed `counters`, so the counts always
// describe exactly the pixels the overlay paints. Every thread stays active (no early return, a uniform channel loop)
// so the SIMD-group reductions see whole groups; lane 0 of each group adds the group's totals with one atomic per
// counter. With the overlay off none of this runs.
kernel void composite_channels(array<texture2d<float, access::read>, kMaxChannels> sources [[texture(0)]],
                               texture2d<float, access::write> target [[texture(kMaxChannels)]],
                               constant ChannelUniform *channels [[buffer(0)]],
                               constant CompositeParams &params [[buffer(1)]],
                               device atomic_uint *counters [[buffer(2)]],
                               uint2 gid [[thread_position_in_grid]],
                               uint lane [[thread_index_in_simdgroup]])
{
    const uint dstW = target.get_width();
    const uint dstH = target.get_height();
    const bool inside = gid.x < dstW && gid.y < dstH;
    const bool overlay = (params.flags & kFlagClippingOverlay) != 0;
    const uint count = min(params.channelCount, kMaxChannels);
    // Clamped, so threads past the edge read a valid texel; their results are masked by `inside`.
    const uint2 src = uint2(min(gid.x * params.srcWidth / max(dstW, 1u), params.srcWidth - 1),
                            min(gid.y * params.srcHeight / max(dstH, 1u), params.srcHeight - 1));

    float3 rgb = float3(0.0);
    bool anyBelow = false;
    bool anyAbove = false;
    for (uint i = 0; i < count; ++i) {   // uniform: every thread runs the same iterations
        const ChannelUniform ch = channels[i];
        if (ch.visible == 0) {
            continue;
        }
        // rint: normalised read * scale is only approximately integral; round so a sample exactly at
        // `min` yields exactly 0 (not a tiny positive residue that gamma > 1 amplifies).
        const float s = rint(sources[i].read(src).r * ch.sampleScale);
        const float minV = ch.colorMin.w;
        float v = clamp((s - minV) / (ch.maxV - minV), 0.0, 1.0);
        v = powr(v, ch.invGamma);
        rgb += v * ch.colorMin.xyz;
        if (overlay) {
            const bool below = inside && s < minV;
            const bool above = inside && s >= ch.maxV;
            anyBelow = anyBelow || below;
            anyAbove = anyAbove || above;
            const uint lo = simd_sum(below ? 1u : 0u);
            const uint hi = simd_sum(above ? 1u : 0u);
            if (lane == 0) {
                if (lo != 0) { atomic_fetch_add_explicit(&counters[i], lo, memory_order_relaxed); }
                if (hi != 0) { atomic_fetch_add_explicit(&counters[kMaxChannels + i], hi, memory_order_relaxed); }
            }
        }
    }

    if (overlay) {
        const uint blue = simd_sum((anyBelow && !anyAbove) ? 1u : 0u);
        const uint red = simd_sum(anyAbove ? 1u : 0u);
        if (lane == 0) {
            if (blue != 0) { atomic_fetch_add_explicit(&counters[2 * kMaxChannels], blue, memory_order_relaxed); }
            if (red != 0) { atomic_fetch_add_explicit(&counters[2 * kMaxChannels + 1], red, memory_order_relaxed); }
        }
    }

    if (inside) {
        float3 color = clamp(rgb, 0.0, 1.0);
        if (anyAbove) {
            color = float3(1.0, 0.0, 0.0);
        } else if (anyBelow) {
            color = float3(0.0, 0.0, 1.0);
        }
        target.write(float4(color, 1.0), gid);
    }
}

// Layout MUST stay identical to `MaxProjectParams` in ProjectionCache.swift (2 x 4 bytes).
struct MaxProjectParams {
    uint sliceCount;   // slices in `slices` (<= 64)
    uint hasPrevious;  // 1: also fold `previous` into the max (chunked projection)
};

// out = max(slices[0...sliceCount-1] [, previous]). Reads are normalised and the output has the
// same unorm format as the inputs, so the max round-trips exactly.
kernel void maxProject(texture2d_array<float, access::read> slices [[texture(0)]],
                       texture2d<float, access::read> previous [[texture(1)]],
                       texture2d<float, access::write> output [[texture(2)]],
                       constant MaxProjectParams &params [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    float m = params.hasPrevious != 0 ? previous.read(gid).r : 0.0;
    for (uint i = 0; i < params.sliceCount; ++i) {
        m = max(m, slices.read(gid, i).r);
    }
    output.write(float4(m, 0.0, 0.0, 1.0), gid);
}
