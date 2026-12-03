#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// Focus Mode backdrop: "folds".
//
// The blurred cover is sampled at three independently moving positions (A, B, C). Each pixel
// takes a softmax blend of the three samples, weighted by their brightness, so the screen breaks
// into regions of the cover's own colours whose boundaries follow the cover's shapes. The
// softmax temperature is high, so regions melt into blurry folds.

namespace {

// Slow waves for the cover's smear (streak bend and length):
// float4(k.x, k.y, phase, speed); wave = sin(dot(k, p) + phase + t * speed).
// Precomputed because deriving them per pixel cost far more than the waves themselves.
constant float4 kWaves[6] = {
    float4(5.969688, -0.342265, 6.225914, 0.198906),
    float4(3.809834, -1.331275, 4.782447, 0.150974),
    float4(0.093572, 4.600906, 2.971076, 0.120897),
    float4(-4.055349, 2.349801, 2.616434, 0.129970),
    float4(4.662751, -3.181777, 2.732487, 0.177278),
    float4(-0.005577, -4.007114, 1.108360, 0.170419)
};

float waves(int first, int count, float2 p, float t) {
    float acc = 0;
    for (int i = first; i < first + count; i++) {
        float4 w = kWaves[i];
        acc += sin(dot(w.xy, p) + w.z + t * w.w);
    }
    return acc;
}

float luma(half3 c) { return dot(float3(c), float3(0.2126, 0.7152, 0.0722)); }

float2 layerUV(float2 p, float4 m, float2 o) {
    float2 q = p - o;
    return float2(m.x * q.x + m.y * q.y, m.z * q.x + m.w * q.y) + 0.5;
}

// Cover atlas (layout in `CoverAtlas`, FocusModeView.swift): the cover in the top N × N,
// then `kStripRows` rows of the edge strip, then one row of containment in red (see `edgeContained`) and texture in green (`edgeTexture`). Row 0 is the unblurred edge colour by angle; rows
// 1…15 blur it around the edge with σ from kStripSigmaMin to kStripSigmaMax (fractions of the full
// turn), geometrically spaced. Each row is N texels: texels 1…N−2 are the samples, texel 0 and
// N−1 repeat the far end, so linear filtering wraps across the seam.
constant int kStripRows = 16;
constant float kStripSigmaMin = 0.001;
constant float kStripSigmaMax = 0.03;
constant float kAtlasExtraRows = float(kStripRows + 1);

/// The sharp cover at `uv` (0…1 over the cover), clamped half a texel inside it.
/// `n`: the atlas width in pixels, passed from Swift: the texture SwiftUI hands the shader can be
/// padded or packed, so `get_width()`/`get_height()` don't describe the image.
float3 coverSharp(texture2d<half> atlas, sampler s, float2 uv, float n) {
    float h = n + kAtlasExtraRows;
    uv = clamp(uv, 0.5 / n, 1.0 - 0.5 / n);
    return float3(atlas.sample(s, float2(uv.x, uv.y * n / h)).rgb);
}

/// The cover's edge colour in direction `turn` (0…1 around, from atan2's −π), blurred around the
/// edge by `sigma` (fraction of the full turn). Linear filtering blends the neighbouring rows.
float3 edgeStrip(texture2d<half> atlas, sampler s, float turn, float sigma, float n) {
    float h = n + kAtlasExtraRows;
    float row = sigma < kStripSigmaMin
        ? sigma / kStripSigmaMin
        : 1.0 + log(sigma / kStripSigmaMin) / log(kStripSigmaMax / kStripSigmaMin) * float(kStripRows - 2);
    row = clamp(row, 0.0, float(kStripRows - 1));
    float x = 1.5 + fract(turn) * (n - 2.0);
    return float3(atlas.sample(s, float2(x / n, (n + row + 0.5) / h)).rgb);
}

/// 0…1: whether an object meets the cover's border in direction `turn`. There the strip carries
/// the background around the object instead of the object, and the smear mustn't start from the
/// cover's own edge pixel either, so the object stays inside the cover.
float edgeContained(texture2d<half> atlas, sampler s, float turn, float n) {
    float h = n + kAtlasExtraRows;
    float x = 1.5 + fract(turn) * (n - 2.0);
    return float(atlas.sample(s, float2(x / n, (n + float(kStripRows) + 0.5) / h)).r);
}

/// 0…1: whether the cover's edge in direction `turn` is a uniform colour with fine texture on top
/// (see `CoverAtlas.texture(of:)`): there the smear starts blurred, so the texture blurs in rather
/// than streaking out.
float edgeTexture(texture2d<half> atlas, sampler s, float turn, float n) {
    float h = n + kAtlasExtraRows;
    float x = 1.5 + fract(turn) * (n - 2.0);
    return float(atlas.sample(s, float2(x / n, (n + float(kStripRows) + 0.5) / h)).g);
}

/// Distance from the centre along unit direction `u` (first quadrant: |u|) to the boundary of a
/// rounded rectangle with half-size `h` and corner radius `r`.
float rayToRoundedRect(float2 u, float2 h, float r) {
    u = max(u, 1e-5);
    float t = min(h.x / u.x, h.y / u.y);                // hit on the straight sides' lines
    float2 c = h - r;                                    // corner circle centre
    float2 hit = u * t;
    if (hit.x > c.x && hit.y > c.y) {                    // in a corner: intersect its circle
        float b = dot(u, c);
        t = b + sqrt(max(b * b - dot(c, c) + r * r, 0.0));
    }
    return t;
}

} // namespace

/// - `position`: pixel in the view. `size`: view size. `t`: seconds.
/// - `decisiveness`: multiplier on brightness differences, normalised per cover on the CPU so
///   low-contrast covers still form distinct regions.
/// - `tex`: the blurred cover, which supplies every colour.
/// - `shape`: a more blurred, 16-bit copy that only decides where boundaries fall, so they
///   follow smooth outlines instead of fine detail or 8-bit steps.
/// - `mA/oA` etc.: per-layer 2×2 matrix (row-major) and offset, mapping screen coords (units of
///   the view's longer side, origin at centre) to texture UV around 0.5. Computed on the CPU.
/// - `cover`: atlas of the sharp cover and its edge strip (see `CoverAtlas`). The cover is
///   embedded at `coverRect` (x, y, width, height in view points) with corner radius
///   `coverRadius`. Its edge smears out into the folds; `coverAmount` (0…1) fades it in.
/// - `smearGrowth` (0…1): how far the smear has poured out since the cover settled.
/// - `hover` (0…1): the cover is hovered; the smear pulls back towards it.
/// - `atlasN`: the cover atlas's width in pixels (its height is that plus `kStripRows` + 1).
/// - `level` (0…1, 0.5 neutral): the music's loudness at the playback position (`FocusPulse`).
/// - `beatT`: seconds on a clock that runs faster while the music swells and slower while it
///   fades (`BeatClock`), for the smear's motion.
/// - `beatSwell` (0…1, 0.5 steady): how fast the loudness is rising (above ½) or falling (below),
///   for the smear's bend.
[[ stitchable ]] half4 focusFolds(float2 position, half4 color, texture2d<half> tex,
                                 texture2d<half> shape, texture2d<half> cover, float2 size,
                                 float decisiveness, float t,
                                 float4 mA, float2 oA, float4 mB, float2 oB, float4 mC, float2 oC,
                                 float4 coverRect, float coverRadius, float coverAmount,
                                 float smearGrowth, float hover, float atlasN, float level,
                                 float beatT, float beatSwell) {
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

    // Softness: higher melts regions further into each other.
    const float temp = 0.35;
    float3 e = exp((S - max(S.x, max(S.y, S.z))) / temp);
    e /= (e.x + e.y + e.z);
    float3 rgb = float3(a) * e.x + float3(b) * e.y + float3(c) * e.z;

    // Saturation boost. Every hue still comes from the cover.
    const float saturation = 1.4;
    float l = dot(rgb, float3(0.2126, 0.7152, 0.0722));
    rgb = clamp(l + (rgb - l) * saturation, 0.0, 1.0);

    // Embedded cover, datamoshed into the folds. The cover itself stays intact; it's the folds
    // around it that change. Each pixel outside the cover takes the colour of the cover's edge
    // where its streak leaves it (streaks fan out from the cover's centre and bend slowly), blurred
    // along the edge more the further out, and fades into the folds with distance. Colour match
    // needs no rule: an edge that matches the folds melts in invisibly, one that differs shows.
    if (coverAmount > 0.0 && coverRect.z > 0.0) {
        float2 half_ = coverRect.zw * 0.5;
        float2 rel = position - (coverRect.xy + half_);
        float2 q = abs(rel) - (half_ - coverRadius);
        float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - coverRadius;
        float W = min(coverRect.z, coverRect.w);

        // The smear can't reach further than its longest streak on the loudest passage (1.28 ×
        // 1.25 × the base reach) allows; past 2.5× that its falloff is under 0.2% and the pixel
        // is left alone. Skips the smear's maths for most of the window, more while hovered (reach
        // 30%) and none at all before the hand-over (nothing shows yet).
        float maxReach = 0.8 * W * 1.28 * 1.25 * smearGrowth * (1.0 - 0.7 * hover);
        if (coverAmount <= 0.0) {
        } else if (d <= 0.0) {
            float2 uv = (position - coverRect.xy) / coverRect.zw;
            rgb = mix(rgb, coverSharp(cover, s, uv, atlasN), coverAmount);
        } else if (d < min(3.0 * W, 2.5 * maxReach)) {
            // Each pixel's streak runs along a ray from the cover's centre, so streaks fan out
            // instead of each side pushing out a parallel band (which drew a plus sign). The
            // streaks bend and sway further down, once their direction is settled.
            float theta = atan2(rel.y, rel.x);
            float2 u = float2(cos(theta), sin(theta));

            // Colour: the cover's edge colour in the ray's direction, blurred around the edge,
            // more the further out: none at the edge, rising fast then levelling off (square
            // root), σ 8% of the side by 0.15× the width out. It comes from the edge strip, built
            // once per cover from the outermost ring of pixels only, so nothing from inside the
            // cover can leak in however strong the blur, and the strip wraps around with no
            // corners to crease. (Blurring 2D copies of the cover pulled in whatever drawing sat
            // near the border, so one side of a white-bordered cover smeared grey.)
            float2 un = u / half_;
            float turnRay = (atan2(un.y, un.x) + M_PI_F) / (2.0 * M_PI_F);

            // Flow: near the cover, streaks leave each side at right angles, then curve into the
            // fan further out. The right-angle direction is the nearest point on a stand-in shape
            // with the cover's sides but corners rounded to a quarter of the width: at a corner
            // it fans out gradually. (The cover's own ~25 pt corner sent a whole 90° wedge of
            // pixels to one tiny arc, which squeezed the smear into hooks around the corners.)
            // The two directions are blended as angles around the cover, not as positions: both
            // always increase as a pixel moves round, so any blend does too, and streaks can't
            // hook or fold. Right at the border it's the pixel's own direction (seamless), at
            // right angles from a few points out, fully the fan by 0.8× the width.
            float rb = max(coverRadius, 0.25 * W);
            float2 qb = abs(rel) - (half_ - rb);
            float2 nearB = (qb.x > 0.0 && qb.y > 0.0)
                ? (half_ - rb) + normalize(qb) * rb                     // on the corner arc
                : (qb.x > qb.y ? float2(half_.x, abs(rel.y)) : float2(abs(rel.x), half_.y));
            nearB *= sign(rel + 1e-4);
            float2 nb = nearB / half_;
            float turnNormal = (atan2(nb.y, nb.x) + M_PI_F) / (2.0 * M_PI_F);
            float normalWeight = smoothstep(0.0, 0.04 * W, d) * (1.0 - smoothstep(0.15 * W, 0.8 * W, d));
            float dTurn = turnNormal - turnRay;
            dTurn -= round(dTurn);                                      // shortest way round
            float turn = fract(turnRay + normalWeight * dTurn);
            float a = turn * 2.0 * M_PI_F - M_PI_F;

            // Bend: the direction turns with a wave of its own angle, so streaks bend and wander,
            // and the whole fan sways to and fro (a term that doesn't depend on the angle). Applied
            // after the right-angle blend so it acts close to the cover too: none in a thin band at
            // the border (5% of the width), so the cover's edge stays put, then easing in and out
            // to full by 0.7× the width, so streaks curve gradually as they leave the cover. The
            // waves go round once and twice per turn (not twice and three times), so neighbouring
            // streaks bend alike and the curves are broad rather than tight.
            // The bend's rate of change with angle stays under 0.25 × (0.6 × 2 + 0.4 × 1) = 0.4,
            // × 1.2 on swells = 0.48 < 1 (the sway adds nothing), and the direction before it
            // already increases with the pixel's angle, so the result does too: the mapping can't
            // fold back on itself, which would mirror the smear into a sharp crease.
            // Runs on the beat clock, and bends further while the music swells, less while it
            // fades (0.85…1.2×).
            float amp = 0.25 * smoothstep(0.05 * W, 0.7 * W, d) * mix(0.85, 1.2, beatSwell);
            float bend = amp * (0.6 * sin(2.0 * a + 0.48 * beatT)
                              + 0.4 * sin(1.0 * a - 0.36 * beatT + 1.3)
                              + 0.35 * sin(0.2 * beatT + 0.7) + 0.2 * sin(0.32 * beatT + 2.1));
            a += bend;
            turn = fract((a + M_PI_F) / (2.0 * M_PI_F));
            u = normalize(float2(cos(a), sin(a)) * half_);              // final streak direction

            // One continuous blur, smooth all the way: σ = full × x² / (x² + 1), x the distance
            // in units of 0.12× the width. From 0 at the border (so the smear starts as the
            // cover's own edge, the streaks leaving it at right angles still distinct) it eases in
            // with the square of the distance, is 40% of full (3.3% of the side) by 0.1× the width,
            // enough to merge fine detail (bristles ~2% of the side), and levels off slowly: 75%
            // by 0.2×, 95% by half the width, so broader colour along the edge (a glow, a band a
            // few % of the side) carries well out before it mixes with its surroundings.
            // (Full blur by 0.1× the width washed such colour out in a short stub; two pieces
            // joined there, fast then slow, showed the join as a faint ring around the cover; a
            // square root was a third of the way to full 1% of the width out, so the smear went
            // flat almost at once.)
            // (A cross-fade from the sharp edge pixel to a separately blurred colour kept a
            // quarter of the sharp pixel at the end of r, and dark detail on a light cover still
            // streaked out as bristles; jumping from it to a blur over a few points drew a line.)
            // The strip holds only the border ring, so however strong the blur, nothing from
            // inside the cover gets in.
            // Ragged: how fast the blur builds varies around the cover (0.7…1.4×, waves of the
            // streak's angle drifting slowly), so it doesn't trace a second, softer square around
            // the cover. Whole numbers of waves per turn, so it joins up all the way round.
            float rag = 0.5 + 0.5 * (0.5 * sin(5.0 * a + 0.21 * t)
                                   + 0.3 * sin(11.0 * a - 0.17 * t + 2.0)
                                   + 0.2 * sin(17.0 * a + 0.29 * t + 4.0));
            float ragged = mix(0.7, 1.4, rag);
            float x2 = d / (0.12 * W * ragged);
            x2 *= x2;
            float sigma = 0.08 * x2 / (x2 + 1.0);                       // fraction of the side
            // Where the edge is a uniform colour with fine texture on top (droplets, grain), or
            // only faint variation (curtain folds), the blur starts at 3.5% of the side right at
            // the border and the smear starts from that, not the edge pixel: the texture blurs in
            // instead of each speck or fold streaking out.
            float textured = edgeTexture(cover, s, turn, atlasN);
            sigma = max(sigma, 0.035 * textured);
            float3 c = edgeStrip(cover, s, turn, sigma * 0.25, atlasN);  // side → full turn
            // Right at the border, the exact cover pixel where the streak leaves it, so the smear
            // continues the cover seamlessly (the strip samples the edge every ~2 pt and ignores
            // the rounded corners). Only over the first 1% of the width, where the strip is
            // barely blurred yet (σ under 1% of the side) and the two agree.
            float2 hit = u * rayToRoundedRect(abs(u), half_, coverRadius);
            float2 src = coverRect.xy + half_ + hit - u * 1.5;
            float3 edgePx = coverSharp(cover, s, (src - coverRect.xy) / coverRect.zw, atlasN);
            // Except where an object meets the border: there the smear starts from the background
            // around it (the strip's unblurred row), so the object ends at the cover's edge.
            edgePx = mix(edgePx, edgeStrip(cover, s, turn, 0.0, atlasN), edgeContained(cover, s, turn, atlasN));
            c = mix(edgePx, c, max(smoothstep(0.0, 0.01 * W, d), textured));

            // Fixed reach, with a per-streak variation (keyed by the streak's direction, drifting)
            // so the outline isn't a perfect halo and streaks grow and recede. No colour-match rule: where
            // the edge matches the folds the smear is simply invisible, where it differs it shows.
            float streak = mix(0.72, 1.28, 0.5 + 0.5 * waves(3, 3, u * 0.5, beatT * 0.85) / 3.0);
            // Pours out after the cover settles; pulls back by 70% while the cover is hovered, so
            // it lifts out of the backdrop like a button.
            // Pulses with the music: 0.8× in quiet passages, up to 1.25× on the loudest hits.
            float pulse = mix(0.8, 1.25, level);
            // Base reach 0.8× the cover's width.
            float reach = max(0.8 * W * streak * pulse * smearGrowth * (1.0 - 0.7 * hover), 1e-3);
            // Gaussian falloff: strong near the edge, then a long, broad fade into the folds.
            float x = d / reach;
            float w = exp(-x * x) * coverAmount;

            // Light leak: where the smear is brighter than the folds it partly adds light (screen
            // blend) instead of covering them, so bright streaks over a dark backdrop glow like
            // rays. Weighted by how much brighter it is and how dark the folds are, so bright
            // covers don't wash out, and faded in over the first 15% of the width so the smear
            // still starts as exactly the cover's colour at its edge.
            float lift = saturate((luma(half3(c)) - luma(half3(rgb))) * 2.0) * (1.0 - luma(half3(rgb)));
            // Hovering also dims the glow by half, so the leak folds back into the cover with the smear.
            float glow = 0.6 * lift * smoothstep(0.0, 0.15 * W, d) * mix(0.8, 1.2, level) * (1.0 - 0.5 * hover);
            float3 lit = mix(c, 1.0 - (1.0 - rgb) * (1.0 - c), glow);
            rgb = mix(rgb, lit, w);
        }
    }
    // Dither by about ±½ of an 8-bit step (interleaved gradient noise), so the long, smooth,
    // near-black gradients on dark covers don't band.
    float noise = fract(52.9829189 * fract(dot(position, float2(0.06711056, 0.00583715))));
    rgb += (noise - 0.5) / 255.0;
    return half4(half3(rgb), 1.0h);
}
