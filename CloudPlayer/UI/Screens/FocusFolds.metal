#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// Focus Mode backdrop: "folds".
//
// The blurred cover is sampled at three independently moving positions (A, B, C). Each pixel
// takes a softmax blend of the three samples, weighted by their brightness, so the screen breaks
// into regions of the cover's own colours whose boundaries follow the cover's shapes. The
// softmax temperature varies across the screen: in most places it's high, so regions melt into
// blurry folds; in small drifting islands it drops, so a boundary sharpens into a crisp cut for
// a short stretch and dissolves again on either side.

namespace {

// Crisp-island waves: float4(k.x, k.y, phase, speed); wave = sin(dot(k, p) + phase + t * speed).
// Precomputed because deriving them per pixel cost far more than the waves themselves.
constant float4 kCrisp[6] = {
    float4(5.969688, -0.342265, 6.225914, 0.198906),
    float4(3.809834, -1.331275, 4.782447, 0.150974),
    float4(0.093572, 4.600906, 2.971076, 0.120897),
    float4(-4.055349, 2.349801, 2.616434, 0.129970),
    float4(4.662751, -3.181777, 2.732487, 0.177278),
    float4(-0.005577, -4.007114, 1.108360, 0.170419)
};

/// Spatial scale of the crisp islands: higher means smaller, more frequent islands.
constant float kCutScale = 0.9;

float waves(int first, int count, float2 p, float t) {
    float acc = 0;
    for (int i = first; i < first + count; i++) {
        float4 w = kCrisp[i];
        acc += sin(dot(w.xy, p) + w.z + t * w.w);
    }
    return acc;
}

/// 0 = blurry fold, 1 = crisp cut. The product of two mid-frequency fields peaks only where
/// both are high, which gives small scattered islands rather than long continuous bands.
/// Thresholds 0.08–0.36: islands cover ~40% of the screen on average and some are on screen at
/// every moment, so there's always a crisp cut somewhere a boundary passes through one.
float crispness(float2 p, float t) {
    p *= kCutScale;
    float f1 = 0.5 + waves(0, 3, p, t) / 6.0;
    float f2 = 0.5 + waves(3, 3, p, t) / 6.0;
    return smoothstep(0.14, 0.42, f1 * f2);
}

float luma(half3 c) { return dot(float3(c), float3(0.2126, 0.7152, 0.0722)); }

float2 layerUV(float2 p, float4 m, float2 o) {
    float2 q = p - o;
    return float2(m.x * q.x + m.y * q.y, m.z * q.x + m.w * q.y) + 0.5;
}

} // namespace

/// - `position`: pixel in the view. `size`: view size. `t`: seconds.
/// - `decisiveness`: multiplier on brightness differences, normalised per cover on the CPU so
///   low-contrast covers still form distinct regions.
/// - `tex`: the blurred cover, which supplies every colour.
/// - `shape`: a more blurred, 16-bit copy that only decides where boundaries fall, so crisp cuts
///   follow smooth outlines instead of fine detail or 8-bit steps.
/// - `mA/oA` etc.: per-layer 2×2 matrix (row-major) and offset, mapping screen coords (units of
///   the view's longer side, origin at centre) to texture UV around 0.5. Computed on the CPU.
[[ stitchable ]] half4 focusFolds(float2 position, half4 color, texture2d<half> tex,
                                 texture2d<half> shape, float2 size, float decisiveness,
                                 float t, float4 mA, float2 oA, float4 mB, float2 oB,
                                 float4 mC, float2 oC) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 p = (position - size * 0.5) / max(size.x, size.y);

    float2 uvA = layerUV(p, mA, oA), uvB = layerUV(p, mB, oB), uvC = layerUV(p, mC, oC);
    half3 a = tex.sample(s, uvA).rgb;
    half3 b = tex.sample(s, uvB).rgb;
    half3 c = tex.sample(s, uvC).rgb;

    // Brightness relative to the three-layer mean decides which layer wins each pixel.
    float3 L = float3(luma(shape.sample(s, uvA).rgb),
                      luma(shape.sample(s, uvB).rgb),
                      luma(shape.sample(s, uvC).rgb));
    float3 S = (L - (L.x + L.y + L.z) / 3.0) * decisiveness;

    // Softness: 0.35 melts regions into folds, 0.006 gives a crisp cut.
    float temp = mix(0.35, 0.006, crispness(p, t));
    float3 e = exp((S - max(S.x, max(S.y, S.z))) / temp);
    e /= (e.x + e.y + e.z);
    float3 rgb = float3(a) * e.x + float3(b) * e.y + float3(c) * e.z;

    // Saturation boost. Every hue still comes from the cover.
    const float saturation = 1.4;
    float l = dot(rgb, float3(0.2126, 0.7152, 0.0722));
    rgb = clamp(l + (rgb - l) * saturation, 0.0, 1.0);
    return half4(half3(rgb), 1.0h);
}
