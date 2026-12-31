// Core Image Metal kernels for NegConv.
// Compiled and linked with -fcikernel (MTL_COMPILER_FLAGS / MTLLINKER_FLAGS).

#include <CoreImage/CoreImage.h>
using namespace metal;

/// Sign-preserving power, so extended-range (negative) values pass through instead of NaN.
static inline float3 spow(float3 x, float3 p) {
    return sign(x) * pow(abs(x), p);
}

/// HSV conversions (branch-free), hue in 0…1.
static inline float3 rgb2hsv(float3 c) {
    float4 K = float4(0.0, -1.0 / 3.0, 2.0 / 3.0, -1.0);
    float4 p = mix(float4(c.bg, K.wz), float4(c.gb, K.xy), step(c.b, c.g));
    float4 q = mix(float4(p.xyw, c.r), float4(c.r, p.yzx), step(p.x, c.r));
    float d = q.x - min(q.w, q.y);
    float e = 1.0e-10;
    return float3(abs(q.z + (q.w - q.y) / (6.0 * d + e)), d / (q.x + e), q.x);
}

static inline float3 hsv2rgb(float3 c) {
    float4 K = float4(1.0, 2.0 / 3.0, 1.0 / 3.0, 3.0);
    float3 p = abs(fract(c.xxx + K.xyz) * 6.0 - K.www);
    return c.z * mix(K.xxx, clamp(p - K.xxx, 0.0, 1.0), c.y);
}

/// Core Image hands kernels PREMULTIPLIED colour. Our maths (log/density, gamma, OkLab) needs
/// the real colour, so every kernel unpremultiplies first and premultiplies its result.
/// Fully transparent pixels (outside the frame, straighten corners) stay transparent black —
/// otherwise "no light through the film" would invert to a huge value and bleed into the
/// background and frame edges as white.
static inline float3 unpremul(coreimage::sample_t s) { return s.rgb / max(s.a, 1.0e-6); }
static inline float4 premul(float3 c, float a) { return a > 0.0 ? float4(c * a, a) : float4(0.0); }

/// Numerically stable softplus: ln(1 + e^z) without overflow.
static inline float3 softplus(float3 z) {
    return max(z, float3(0.0)) + log(1.0 + exp(-abs(z)));
}

/// Linear sRGB ↔ OkLab (Björn Ottosson, 2020). Sign-preserving cube root keeps
/// extended-range (negative) values finite.
static inline float3 linearSRGBToOklab(float3 c) {
    float l = 0.4122214708 * c.r + 0.5363325363 * c.g + 0.0514459929 * c.b;
    float m = 0.2119034982 * c.r + 0.6806995451 * c.g + 0.1073969566 * c.b;
    float s = 0.0883024619 * c.r + 0.2817188376 * c.g + 0.6299787005 * c.b;
    float3 q = spow(float3(l, m, s), float3(1.0 / 3.0));
    return float3(0.2104542553 * q.x + 0.7936177850 * q.y - 0.0040720468 * q.z,
                  1.9779984951 * q.x - 2.4285922050 * q.y + 0.4505937099 * q.z,
                  0.0259040371 * q.x + 0.7827717662 * q.y - 0.8086757660 * q.z);
}

static inline float3 oklabToLinearSRGB(float3 lab) {
    float l = lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z;
    float m = lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z;
    float s = lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z;
    l = l * l * l; m = m * m * m; s = s * s * s;
    return float3( 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                  -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                  -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s);
}

/// Luminance in EV from mid-grey (0.18), floored at −12 EV. Used by the local
/// Highlights / Shadows (negToneGuide and negTone must agree on it).
static inline float toneEV(float3 lin) {
    float Y = dot(max(lin, float3(0.0)), float3(0.2126, 0.7152, 0.0722));
    return log2(max(Y, 0.18 * 2.44140625e-4) / 0.18);
}

/// AgX (Troy Sobotka; constants of the widely used Blender-matching "minimal" version).
/// Based on Benjamin Wrensch's MIT-licensed implementation; see THIRD_PARTY_NOTICES.md.
///   1. inset: pull the Rec.709 primaries toward each other (with a slight rotation), so bright
///      saturated colours reach the shoulder in all three channels together → smooth path to white
///      instead of hue skews (blue → cyan, orange → yellow) and hard per-channel clipping;
///   2. log2 encode over mid-grey −10 … +6.5 EV, normalised to 0…1;
///   3. per-channel sigmoid (polynomial fit), output is display-encoded (≈ γ 2.2);
///   4. look: ASC CDL slope/offset/power + saturation (Rec.709 luma), as Blender's looks;
///   5. outset (inverse-ish matrix) restores saturation, then back to linear with γ 2.2.
/// Matrices are written column by column (Metal float3x3 takes columns), like the GLSL source.
/// Rows sum to 1, so neutrals stay neutral. Output lies in 0…1 (plus tiny outset overshoot).
static inline float3 agxTone(float3 lin, float4 slopeOffset, float2 powSat) {
    const float3x3 inset = float3x3(
        float3(0.842479062253094, 0.0423282422610123, 0.0423756549057051),
        float3(0.0784335999999992, 0.878468636469772, 0.0784336),
        float3(0.0792237451477643, 0.0791661274605434, 0.879142973793104));
    const float3x3 outset = float3x3(
        float3(1.19687900512017, -0.0528968517574562, -0.0529716355144438),
        float3(-0.0980208811401368, 1.15190312990417, -0.0980434501171241),
        float3(-0.0990297440797205, -0.0989611768448433, 1.15107367264116));
    const float minEV = -12.47393, maxEV = 4.026069;

    float3 x = inset * lin;
    x = clamp(log2(max(x, float3(1.0e-10))), minEV, maxEV);
    x = (x - minEV) / (maxEV - minEV);
    float3 x2 = x * x, x4 = x2 * x2;
    float3 y = 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4
             - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232;
    // Look (identity for "Base").
    y = pow(max(y * slopeOffset.xyz + slopeOffset.w, float3(0.0)), float3(powSat.x));
    float luma = dot(y, float3(0.2126, 0.7152, 0.0722));
    y = luma + powSat.y * (y - luma);
    y = outset * y;
    return spow(y, float3(2.2));
}

/// Linear sRGB ↔ linear Rec. 2020 (both D65; rows sum to 1, so neutrals stay neutral).
static inline float3 srgbTo2020(float3 c) {
    return float3(dot(float3(0.627403896, 0.329283038, 0.043313066), c),
                  dot(float3(0.069097289, 0.919540395, 0.011362316), c),
                  dot(float3(0.016391439, 0.088013308, 0.895595253), c));
}
static inline float3 rec2020ToSRGB(float3 c) {
    return float3(dot(float3(1.660491002, -0.587641139, -0.072849863), c),
                  dot(float3(-0.124550475, 1.132899897, -0.008349422), c),
                  dot(float3(-0.018150763, -0.100578898, 1.118729661), c));
}

/// The parametric print / base curve (see negTone, step 2). Input offset w in ln units.
static inline float3 filmicTone(float3 lin, float4 paper, float2 soft) {
    float3 x = log(max(lin, float3(1.0e-6)) / 0.18) + paper.w;
    float3 y = paper.y * x + log(0.18);
    float3 y1 = -soft.x * softplus(-y / soft.x);                      // shoulder → paper white
    return exp(paper.z + soft.y * softplus((y1 - paper.z) / soft.y)); // toe → paper black
}

extern "C" {
namespace coreimage {

/// Guided-filter input for the local Highlights / Shadows: r = ev, g = ev² (opaque).
float4 negToneGuide(sample_t s, float3 gain) {
    float ev = toneEV(unpremul(s) * gain);
    return float4(ev, ev * ev, 0.0, 1.0);
}

/// The same at a quarter of the size: each pixel averages (ev, ev²) of the 4 × 4 it covers, so the
/// means and variances the guided filter needs stay right.
float4 negToneGuideDown(coreimage::sampler s, float3 gain, float2 origin, coreimage::destination dest) {
    float2 p = origin + dest.coord() * 4.0;
    float2 sum = float2(0.0);
    for (int y = 0; y < 4; y++) {
        for (int x = 0; x < 4; x++) {
            float4 c = s.sample(s.transform(p + float2(float(x) - 1.5, float(y) - 1.5)));
            float ev = toneEV(c.rgb / max(c.a, 1.0e-6) * gain);
            sum += float2(ev, ev * ev);
        }
    }
    return float4(sum / 16.0, 0.0, 1.0);
}

/// Guided-filter coefficients from the blurred (ev, ev²): a = var / (var + ε), b = (1 − a)·mean.
/// Flat areas (var ≪ ε) → a ≈ 0, the map is the local mean (texture ignored); strong edges
/// (var ≫ ε) → a ≈ 1, the map follows the pixel (no halo across the edge).
float4 negToneCoef(sample_t m, float eps) {
    float mean = m.r;
    float var = max(m.g - mean * mean, 0.0);
    float a = var / (var + eps);
    return float4(a, (1.0 - a) * mean, 0.0, 1.0);
}


/// Clarity's brightness map: two guided filters (large and small features) blended into one,
/// base = r · ev + g. b carries the layers' Clarity (Σ mask · amount) to negTone.
float4 negClarityGuide(sample_t large, sample_t small, sample_t local) {
    float2 ab = mix(small.rg, large.rg, 0.65);
    return float4(ab, local.r, 1.0);
}

/// Density inversion of a linear, camera-scanned colour negative.
///
///   T  = raw / base            transmittance relative to the film base (orange mask removed)
///   D  = −log10(T)             density above base, ≥ 0 for image areas, capped at 3.0
///   L  = 10^(slope·(D − dWhite)) back to scene-linear; dWhite maps to 1.0
///   L' = (L − lbp)/(1 − lbp)   linear black point; dBlack maps to 0.0
///
/// slope = range / (dWhite − dBlack) per channel equalises the three dye layers' contrast,
/// which is what removes most of the colour crossover. lbp = 10^(−range).
float4 negInvert(sample_t s, float3 base, float3 dWhite, float3 slope, float lbp) {
    // Transmittance floor 10^-3 = density cap 3.0 D above base (Analyzer.maxDensity). Real
    // colour-negative dyes stay below that; anything lower is sensor noise or demosaic
    // undershoot in very dense areas, which would otherwise invert to extreme speckles.
    float3 t = max(unpremul(s) / base, float3(1.0e-3));
    float3 d = -log10(t);
    float3 L = exp10(slope * (d - dWhite));
    float3 o = (L - lbp) / (1.0 - lbp);
    return premul(o, s.a);
}

/// Positive adjustments.
///   1. gain: exposure (2^EV) × white-balance channel gains — physically correct in LINEAR light.
///   2. levels: done on a perceptual (γ 2.2) encoding, where black/white/midtone sliders behave
///      the way photographers expect; per channel first, then master. Back to linear after.
///   2. paper (optional): print curve in log-log space — straight line of slope `grade` through
///      mid-grey (0.18 stays 0.18), soft shoulder into paper white (1.0), soft toe into paper black.
///   3. levels (as above).
/// No clamping anywhere: values outside 0…1 survive to the output stage (paper maps into 0…1).
/// paper: x = off / filmic / AgX (0/1/2), y = grade, z = ln(paper black), w = input offset (ln units); soft: x = shoulder, y = toe.
float4 negTone(sample_t s, sample_t guide, float3 gain,
               float3 cBlack, float3 cWhite, float3 cGamma,
               float3 master /* x = black, y = white, z = gamma */,
               float4 paper, float2 soft, float3 sliders /* highlights, shadows, contrast */,
               float4 agxSlopeOffset, float2 agxPowSat,
               float2 wide /* x = 1: Rec. 2020 rendering, y = highlight slope − 1 */,
               sample_t local /* layers: Σ mask · (highlights, shadows, contrast) */,
               sample_t clean /* noise-free copy of s for lifted shadows (ShadowCleaner) */,
               float smart /* 1 = raised shadows use it */,
               sample_t fine /* Clarity's brightness map + the layers' amount (negClarityGuide) */,
               float clarity) {
    float3 lin = unpremul(s) * gain;
    // Layers add to the global sliders where their mask is, so both use one brightness map.
    float2 hs = clamp(sliders.xy + local.rg, float2(-1.0), float2(1.0));
    float contrast = sliders.z + local.b;
    // Highlights / shadows: one exposure change per pixel (same gain on R, G, B, so hue and
    // saturation ratios are kept), weighted by the LOCAL brightness in EV from mid-grey —
    // the edge-aware brightness map `base` from the guided filter (see negToneGuide):
    //   base = a̅ · ev + b̅      (guide.r = a̅, guide.g = b̅; a̅ = 1, b̅ = 0 → the pixel itself)
    // Inside a bright region the gain is almost constant, so its texture keeps its contrast.
    //   highlights: smoothstep from 0 to +2.5 EV, so it reaches everything up to clipping
    //   shadows:    Gaussian around −2.5 EV (σ ≈ 1.8 EV): opens shadows, leaves black and mids
    // Max ±1.5 EV. Raised shadows of digital frames work differently (smart, below).
    if (hs.x != 0.0 || hs.y != 0.0) {
        bool lift = smart > 0.5 && hs.y > 0.0;
        float3 quiet = unpremul(clean) * gain;
        // The guide was made from the clean copy when smart is on.
        float ev = toneEV(smart > 0.5 ? quiet : lin);
        float own = ev;
        float4 g = guide;          // not premultiplied: guide images are opaque
        ev = g.r * ev + g.g;
        float dh = 1.5 * hs.x * smoothstep(0.0, 2.5, ev);
        if (wide.x > 0.5 && hs.x < 0.0) {
            // New roll-off: above mid-grey the brightness map is compressed with a constant
            // slope (soft knee, 0.35 EV) chosen in Pipeline.toned so that sensor white lands
            // clear of display white. An even slope keeps gradients in a bright sky, where a
            // fixed −1.5 EV shift pushes only part of it back below white.
            float knee = 0.35;
            dh = -hs.x * wide.y * knee * softplus(float3(ev / knee)).x;
        }
        if (lift) {
            // Smart shadows: the brightness map is compressed below −0.9 EV (soft knee), the
            // mirror image of the highlight roll-off. The deeper, the more lift, up to ≈ 5 EV
            // at +100, but the order of tones stays, so black areas still look the darkest.
            float up = 0.72 * 0.7 * softplus(float3((-0.9 - ev) / 0.7)).x * hs.y;
            up = 6.5 * tanh(up / 6.5);
            // Full noise removal from 1.5 EV of lift; without lift the pixel is untouched.
            float w = smoothstep(0.0, 1.5, up);
            // The last stops hold hardly any true colour: fade it instead of amplifying a cast.
            float Y = dot(quiet, float3(0.2126, 0.7152, 0.0722));
            quiet = mix(float3(Y), quiet, 1.0 - 0.7 * w * (1.0 - smoothstep(-8.5, -4.5, ev)));
            lin = mix(lin, quiet, w);
            // Some extra local contrast, growing with the lift, against flat grey shadows.
            lin *= exp2(dh + up + 0.08 * up * clamp(own - ev, -1.5, 1.5));
        } else {
            float zs = (ev + 2.5) / 1.8;
            float ws = exp(-zs * zs);
            lin *= exp2(dh + 1.5 * hs.y * ws);
        }
    }
    // Clarity: medium-size detail = brightness minus an edge-aware smooth map of it, in EV. It is
    // stretched (or, below 0, flattened) with one gain for R, G, B, so colour ratios stay. The map
    // follows strong edges, so there is no halo around a tree against the sky; tanh limits the
    // rest. Fades out in the deepest tones, where detail is mostly noise.
    float clear = clamp(clarity + fine.b, -1.0, 1.0);
    if (clear != 0.0) {
        float ev = toneEV((smart > 0.5 ? unpremul(clean) : unpremul(s)) * gain);
        float detail = ev - (fine.r * ev + fine.g);
        float k = clear * (clear > 0.0 ? 1.6 : 0.8);
        lin *= exp2(k * 0.9 * tanh(detail / 0.9) * smoothstep(-7.0, -4.0, toneEV(lin)));
    }
    // Contrast: slope 2^(0.8 · c) in log light around the scene brightness that the base
    // curve shows as mid-grey, one gain for R, G, B (colour ratios kept). Before the curve, so
    // raised highlights still roll off. Constant gain beyond ±5 EV: deep-shadow noise isn't
    // stretched.
    if (contrast != 0.0) {
        float ev = toneEV(lin) + (paper.x > 0.5 ? paper.w * 1.44269504 : 0.0);
        lin *= exp2(clamp(ev, -5.0, 5.0) * (exp2(0.8 * clamp(contrast, -1.5, 1.5)) - 1.0));
    }
    if (paper.x > 1.5) {
        // AgX base curve (positive frames); paper.w = same input offset as the filmic curve.
        lin = agxTone(lin * exp(paper.w), agxSlopeOffset, agxPowSat);
    } else if (paper.x > 0.5 && wide.x > 0.5) {
        // In Rec. 2020, so colours outside sRGB aren't cut off by the log. Per channel, bright
        // colours bleach and shift hue (orange → yellow); one factor from the luminance keeps
        // hue and saturation but looks hard. 40 / 60 of the two; neutrals are identical in both.
        float3 c = max(srgbTo2020(lin), float3(0.0));
        float Y = max(dot(c, float3(0.2627, 0.6780, 0.0593)), 1.0e-6);
        float3 keep = c * (filmicTone(float3(Y), paper, soft).x / Y);
        // Near zero that factor breaks down: smart Shadows can leave channels at or below 0, and
        // the result jumps to black or to a pure colour. There it fades to per channel only,
        // which always lands on the curve's black. 0.002 is ≈ 6.5 EV below mid-grey.
        const float k2 = 2.0e-3 * 2.0e-3;
        lin = rec2020ToSRGB(mix(filmicTone(c, paper, soft), keep, 0.6 * Y * Y / (Y * Y + k2)));
    } else if (paper.x > 0.5) {
        lin = filmicTone(lin, paper, soft);
    }
    float3 e = spow(lin, float3(1.0 / 2.2));
    e = (e - cBlack) / max(cWhite - cBlack, float3(1.0e-4));
    e = spow(e, 1.0 / cGamma);
    e = (e - master.x) / max(master.y - master.x, 1.0e-4);
    e = spow(e, float3(1.0 / master.z));
    return premul(spow(e, float3(2.2)), s.a);
}


/// Colour mixer: per-band hue / saturation / luminance on γ 2.2-encoded HSV.
/// Band centres (degrees): red 0, orange 30, yellow 60, green 120, aqua 180, blue 225,
/// purple 270, magenta 315. Each pixel's adjustment is linearly interpolated between the two
/// bands its hue falls between, so there are no seams. Low-saturation pixels are protected
/// (neutral greys and whites don't shift).
/// Arguments: hue shift in degrees, saturation and luminance in −1…1; bands 0–3 in *A, 4–7 in *B.
/// wide = 1: the change is made in Rec. 2020 (HSV can't hold colours outside its primaries);
/// the bands are still found by sRGB hue, as the picker and the slider names mean them.
float4 negColorMix(sample_t s, float4 hueA, float4 hueB, float4 satA, float4 satB,
                   float4 lumA, float4 lumB, float wide) {
    float3 e = spow(unpremul(s), float3(1.0 / 2.2));
    float3 hsv = rgb2hsv(max(e, float3(0.0)));

    float centres[9] = { 0.0, 30.0, 60.0, 120.0, 180.0, 225.0, 270.0, 315.0, 360.0 };
    float H[8] = { hueA.x, hueA.y, hueA.z, hueA.w, hueB.x, hueB.y, hueB.z, hueB.w };
    float S[8] = { satA.x, satA.y, satA.z, satA.w, satB.x, satB.y, satB.z, satB.w };
    float L[8] = { lumA.x, lumA.y, lumA.z, lumA.w, lumB.x, lumB.y, lumB.z, lumB.w };

    float h = hsv.x * 360.0;
    int i = 0;
    for (int k = 0; k < 8; k++) { if (h >= centres[k]) { i = k; } }
    int j = (i + 1) % 8;
    float t = (h - centres[i]) / (centres[i + 1] - centres[i]);

    float w = smoothstep(0.03, 0.25, hsv.y);           // protect neutrals
    float dh = mix(H[i], H[j], t) * w;
    float ds = mix(S[i], S[j], t) * w;
    float dl = mix(L[i], L[j], t) * w;

    if (wide > 0.5) {
        hsv = rgb2hsv(spow(max(srgbTo2020(unpremul(s)), float3(0.0)), float3(1.0 / 2.2)));
    }

    hsv.x = fract(hsv.x + dh / 360.0 + 1.0);
    hsv.y = clamp(hsv.y * (1.0 + ds), 0.0, 1.0);
    hsv.z = hsv.z * (1.0 + 0.5 * dl);

    float3 rgb = spow(hsv2rgb(hsv), float3(2.2));
    return premul(wide > 0.5 ? rec2020ToSRGB(rgb) : rgb, s.a);
}

/// Black & white: one grey value from the linear Rec. 2020 channels, like a glass filter in front of
/// film. wb: white-balance gains (no exposure); weights sum to 1, so neutrals keep their brightness.
/// Weights below 0 could take a strong opposite colour to black or beyond: under 12 % of its
/// luminance the value eases out exponentially instead, always above 0 and without a kink.
///
/// Colour brightness: ±1.5 EV per band at ±1, interpolated between the two bands (OkLab hue centres
/// hA, hB in degrees, ascending) and fading out towards grey over the saturation range fade.xy.
///
/// Noise: subtracting channels multiplies their noise, worst in the shadows of the red filter. So the
/// ratio filtered / plain brightness is also taken from `colour` (the picture from negMaskSmooth, smooth
/// but with edges in place). Where the pixel's own ratio differs by no more than sensor noise would
/// explain (variance ≈ noise / Y, more in deep shadow, where the sensor's own noise adds to it), the smooth one is used; real colour detail differs more and stays.
/// The fine detail of the picture itself comes from Y, which is never smoothed.
/// fade.z = 0: `colour` isn't there (plain luminance needs neither).
float4 negBlackWhite(sample_t s, sample_t colour, float3 wb, float3 weights,
                     float4 lumA, float4 lumB, float4 hA, float4 hB, float3 fade,
                     float exposure, float noise) {
    if (s.a <= 0.0) return float4(0.0);
    float3 lin = unpremul(s) * wb;
    float3 c = srgbTo2020(lin);
    float Y = max(dot(c, float3(0.2627, 0.6780, 0.0593)), 1.0e-6);
    float r = dot(weights, c) / Y;
    if (fade.z > 0.5 && noise > 0.0) {
        // The smooth colour at this pixel's own lightness (the inverse of negMaskInput).
        float L = max(linearSRGBToOklab(lin * exposure).x, 0.0);
        float3 q = srgbTo2020(oklabToLinearSRGB(float3(L, (colour.gb - 0.5) * (L + 0.1))));
        float rs = dot(weights, q) / max(dot(q, float3(0.2627, 0.6780, 0.0593)), 1.0e-6);
        float d = r - rs;
        r = rs + d * d * d / (d * d + noise / Y * (1.0 + 0.01 / Y));
    }
    float y = Y * (r < 0.12 ? 0.12 * exp((r - 0.12) / 0.12) : r);
    if (fade.z > 0.5) {
        float2 v = colour.gb - 0.5;
        float centre[9] = { hA.x, hA.y, hA.z, hA.w, hB.x, hB.y, hB.z, hB.w, hA.x + 360.0 };
        float L[8] = { lumA.x, lumA.y, lumA.z, lumA.w, lumB.x, lumB.y, lumB.z, lumB.w };
        float h = atan2(v.y, v.x) * 57.29578;
        if (h < centre[0]) h += 360.0;
        int i = 0;
        for (int k = 0; k < 8; k++) { if (h >= centre[k]) { i = k; } }
        float t = clamp((h - centre[i]) / (centre[i + 1] - centre[i]), 0.0, 1.0);
        y *= exp2(1.5 * mix(L[i], L[(i + 1) % 8], t) * smoothstep(fade.x, fade.y, length(v)));
    }
    return premul(float3(y), s.a);
}

/// Global saturation and vibrance in OkLab: only chroma (a, b) is scaled, lightness L is
/// untouched, so brightness doesn't shift the way HSV saturation does (yellows glowing,
/// blues darkening).
/// Vibrance is weighted towards dull colours (low chroma) and away from skin tones
/// (OkLab hue ≈ 55°), so it lifts muted areas without overcooking faces or saturated objects.
float4 negPresence(sample_t s, float sat, float vib) {
    float3 lab = linearSRGBToOklab(unpremul(s));
    float C = length(lab.yz);
    float w = 1.0 - smoothstep(0.0, 0.20, C);
    if (vib > 0.0) {
        float h = atan2(lab.z, lab.y) * 57.29578;           // degrees
        float dh = h - 55.0;
        w *= 1.0 - 0.6 * exp(-(dh * dh) / (2.0 * 20.0 * 20.0)) * smoothstep(0.02, 0.06, C);
    }
    float k = max(0.0, (1.0 + sat) * (1.0 + vib * w));
    lab.yz *= k;
    return premul(oklabToLinearSRGB(lab), s.a);
}


/// One channel of the curves LUT (1024 × 1, entry i = curve(i / (n − 1))), linearly
/// interpolated; beyond 0…1 extrapolated with the end-segment slope, so extended-range
/// values keep a sensible mapping (identity curves stay identity).
static inline float lutAt(coreimage::sampler lut, float v, float n, int ch) {
    float4 s = lut.sample(lut.transform(float2(v * (n - 1.0) + 0.5, 0.5)));
    return s[ch];
}

static inline float curve1(coreimage::sampler lut, float x, float n, int ch) {
    float h = 1.0 / (n - 1.0);
    if (x > 1.0) {
        float y1 = lutAt(lut, 1.0, n, ch), y0 = lutAt(lut, 1.0 - h, n, ch);
        return y1 + (x - 1.0) * (y1 - y0) / h;
    }
    if (x < 0.0) {
        float y0 = lutAt(lut, 0.0, n, ch), y1 = lutAt(lut, h, n, ch);
        return y0 + x * (y1 - y0) / h;
    }
    return lutAt(lut, x, n, ch);
}

/// Tone curves on γ 2.2 values (the LUT already holds master ∘ channel).
float4 negCurves(coreimage::sampler src, coreimage::sampler lut, float n) {
    float4 s = src.sample(src.coord());
    if (s.a <= 0.0) return float4(0.0);
    float3 g = spow(s.rgb / s.a, float3(1.0 / 2.2));
    float3 o = float3(curve1(lut, g.r, n, 0), curve1(lut, g.g, n, 1), curve1(lut, g.b, n, 2));
    return premul(spow(o, float3(2.2)), s.a);
}


/// Output clipping overlay. m0…m2: rows of the working (linear sRGB) → output-primaries matrix;
/// lim.x / lim.y: linear values the output encoding shows as pure black / pure white.
/// Highlights (any channel ≥ white) → red, shadows (any channel ≤ black) → blue, both (a colour
/// outside the output gamut on both sides) → magenta. Everything else passes through.
float4 negClip(coreimage::sample_t s, float3 m0, float3 m1, float3 m2, float2 lim) {
    if (s.a <= 0.0) return s;
    float3 c = unpremul(s);
    float3 o = float3(dot(m0, c), dot(m1, c), dot(m2, c));
    bool hi = any(o >= float3(lim.y));
    bool lo = any(o <= float3(lim.x));
    if (!hi && !lo) return s;
    float3 k = (hi && lo) ? float3(1.0, 0.0, 1.0) : (hi ? float3(1.0, 0.0, 0.0) : float3(0.0, 0.25, 1.0));
    return premul(k, s.a);
}


/// Soft fit into the output colour space, for the wide-gamut rendering. A colour outside is
/// pulled toward the grey of its own luminance (in output primaries: rows o*, back with rows b*,
/// luminance weights yw) until every channel is within 0…1. The first 80 % of the way from
/// grey to the gamut edge is untouched, the rest is compressed, so gradients don't break at the
/// edge and hue holds, where plain clipping would turn orange into yellow.
float4 negGamutFit(coreimage::sample_t s, float3 o0, float3 o1, float3 o2,
                   float3 b0, float3 b1, float3 b2, float3 yw) {
    if (s.a <= 0.0) return s;
    float3 c = unpremul(s);
    float3 o = float3(dot(o0, c), dot(o1, c), dot(o2, c));
    float Y = clamp(dot(yw, o), 0.0, 1.0);
    float3 d = o - Y;
    float over = max3(d.r, d.g, d.b) / max(1.0 - Y, 1.0e-4);
    float under = -min3(d.r, d.g, d.b) / max(Y, 1.0e-4);
    float x = max(over, under);
    const float t = 0.8;
    if (x > t) { d *= (t + (1.0 - t) * tanh(min((x - t) / (1.0 - t), 20.0))) / x; }
    o = Y + d;
    return premul(float3(dot(b0, o), dot(b1, o), dot(b2, o)), s.a);
}


/// Sharpening, step 1: luma of the γ 2.2-encoded colour (Rec. 709 weights) as an opaque grey
/// image, which Swift then blurs. Encoded, not linear: an unsharp mask on linear values makes
/// lopsided halos (strong bright rims, weak dark ones); on γ values they look even.
float4 negSharpLuma(coreimage::sample_t s) {
    float3 e = spow(unpremul(s), float3(1.0 / 2.2));
    float y = dot(e, float3(0.2126, 0.7152, 0.0722));
    return float4(y, y, y, 1.0);
}

/// Sharpening, step 2: luminance-only unsharp mask.
///   d = Y − blur(Y)                          detail at the chosen radius (γ-encoded luma)
///   w = smoothstep(t/2, 3t/2, |d|)           soft threshold: small differences (grain, noise,
///                                             smooth tones) are left alone, real edges pass
///   e' = e + amount · w · d                   same offset on R, G and B → only brightness
///                                             changes, so no colour fringes and no boosted
///                                             chroma noise in the dye clouds.
float4 negSharpen(coreimage::sample_t s, coreimage::sample_t blurred, float amount, float threshold) {
    if (s.a <= 0.0) return s;
    float3 e = spow(unpremul(s), float3(1.0 / 2.2));
    float y = dot(e, float3(0.2126, 0.7152, 0.0722));
    float d = y - blurred.r;
    float w = threshold > 0.0 ? smoothstep(0.5 * threshold, 1.5 * threshold, abs(d)) : 1.0;
    e += amount * w * d;
    return premul(spow(e, float3(2.2)), s.a);
}

// MARK: - Panorama (see Panorama.stitched)

/// One frame placed on the panorama canvas. r0…r2: canvas pixel → frame pixel (homography).
/// Catmull-Rom (cubic = 1) keeps fine detail where a frame lands between pixels, and returns the
/// exact pixels where it doesn't. Outside the frame: transparent.
float4 negPanoWarp(coreimage::sampler src, float3 r0, float3 r1, float3 r2, float2 size, float cubic,
                   coreimage::destination dest) {
    float3 d = float3(dest.coord(), 1.0);
    float2 p = float2(dot(r0, d), dot(r1, d)) / dot(r2, d);
    if (any(p < float2(0.0)) || any(p > size)) return float4(0.0);
    float2 lo = float2(0.5), hi = size - 0.5;
    if (cubic < 0.5) return float4(src.sample(src.transform(clamp(p, lo, hi))).rgb, 1.0);
    float2 b = floor(p - 0.5) + 0.5, f = p - b;
    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f)), w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f)), w3 = f * f * (-0.5 + 0.5 * f);
    float wx[4] = { w0.x, w1.x, w2.x, w3.x }, wy[4] = { w0.y, w1.y, w2.y, w3.y };
    float3 sum = float3(0.0);
    for (int j = 0; j < 4; j++) {
        for (int i = 0; i < 4; i++) {
            float2 q = clamp(b + float2(float(i) - 1.0, float(j) - 1.0), lo, hi);
            sum += wx[i] * wy[j] * src.sample(src.transform(q)).rgb;
        }
    }
    return float4(sum, 1.0);
}

/// Weighted sums over the frames (rgb = Σ w·c, a = Σ w; not colours yet). Detail = frame minus
/// its smooth tones, switched sharply at the seams; tones are faded widely.
float4 negPanoDetail(coreimage::sample_t acc, coreimage::sample_t full, coreimage::sample_t low,
                     coreimage::sample_t w, float gain) {
    float a = full.a * w.r;
    return acc + float4((full.rgb - low.rgb) * gain * a, a);
}
float4 negPanoTones(coreimage::sample_t acc, coreimage::sample_t low, coreimage::sample_t w, float gain) {
    float a = low.a * w.g;
    return acc + float4(low.rgb * gain * a, a);
}
float4 negPanoMerge(coreimage::sample_t detail, coreimage::sample_t tones) {
    if (tones.a <= 0.0 || detail.a <= 0.0) return float4(0.0, 0.0, 0.0, 1.0);    // empty corner: black
    return float4(detail.rgb / detail.a + tones.rgb / tones.a, 1.0);
}

// MARK: - Local adjustment layers

/// Mask of one layer, generated from the destination pixel position (framed-image pixels).
/// g0/g1: geometry (see Pipeline.layerMask), g2 = (kind 0 linear / 1 radial / 2 whole picture, invert, opacity).
/// Linear: full effect up to point a, smooth fade to zero at point b (smoothstep: no visible
/// band at either end of the transition, like a good graduated filter).
/// Radial: ellipse given by its centre and two perpendicular semi-axis vectors; the soft edge
/// starts at (1 − feather) of the radius.
float4 negLayerMask(float4 g0, float4 g1, float4 g2, coreimage::destination dest) {
    float2 p = dest.coord();
    float m;
    if (g2.x < 0.5) {
        float2 a = g0.xy, d = g0.zw - g0.xy;
        float t = dot(p - a, d) / max(dot(d, d), 1.0e-6);
        m = 1.0 - smoothstep(0.0, 1.0, t);
    } else if (g2.x > 1.5) {
        m = 1.0;
    } else {
        float2 d = p - g0.xy;
        float u = dot(d, g0.zw) / max(dot(g0.zw, g0.zw), 1.0e-6);
        float v = dot(d, g1.xy) / max(dot(g1.xy, g1.xy), 1.0e-6);
        float r = sqrt(u * u + v * v);
        float f = clamp(g1.z, 0.002, 1.0);
        m = 1.0 - smoothstep(1.0 - f, 1.0, r);
    }
    if (g2.y > 0.5) m = 1.0 - m;
    m *= g2.z;
    return float4(m, m, m, 1.0);
}

/// Brightness and colour of the (lightly blurred) picture for masks, before any local change:
///   r = lightness L* / 100 after exposure, white balance and the base curve, as the eye sees it
///   g, b = OkLab a, b relative to the lightness: direction = hue, length = saturation, both
///          independent of the exposure
/// r is stored minus 0.5, so all three lie around zero, where half floats are precise.
float4 negMaskInput(coreimage::sample_t s, float3 gain, float4 paper, float2 soft,
                    float4 agxSlopeOffset, float2 agxPowSat) {
    float3 lin = unpremul(s) * gain;
    float Y = dot(max(lin, float3(0.0)), float3(0.2126, 0.7152, 0.0722));
    if (paper.x > 1.5) {
        Y = dot(agxTone(float3(Y * exp(paper.w)), agxSlopeOffset, agxPowSat), float3(0.2126, 0.7152, 0.0722));
    } else if (paper.x > 0.5) {
        Y = filmicTone(float3(Y), paper, soft).x;
    }
    Y = max(Y, 0.0);
    float v = Y > 0.008856 ? 1.16 * pow(Y, 1.0 / 3.0) - 0.16 : 9.033 * Y;
    float3 lab = linearSRGBToOklab(lin);
    float2 c = lab.yz / (max(lab.x, 0.0) + 0.1);
    return float4(clamp(v, 0.0, 1.0) - 0.5, clamp(c, float2(-0.5), float2(0.5)), 1.0);
}

float4 negMaskProducts(coreimage::sample_t s) { return float4(s.r * s.rgb, 1.0); }

/// Guided filter with the lightness as guide: from the local means of the values (mean) and of
/// lightness × value (products). Noise and fine texture are averaged out, edges stay in place.
/// Returned as (lightness + 0.5, colour vector + 0.5), so every channel is positive.
float4 negMaskSmooth(coreimage::sample_t s, coreimage::sample_t mean, coreimage::sample_t products, float eps) {
    float3 cov = products.rgb - mean.r * mean.rgb;
    float3 k = cov / (max(cov.r, 0.0) + eps);
    return float4(mean.rgb + k * (s.r - mean.r) + float3(1.0, 0.5, 0.5), 1.0);
}

/// Limits a shape mask to a range of brightness and / or colour (image from negMaskSmooth).
/// bright = (low, high, softness, on); colour = (hue, half width, softness, on), in radians;
/// neutral: saturation range over which the colour range fades in. A range that reaches 0 or 100
/// is open at that end. invert: everything but the ranges (whole-picture masks).
float4 negMaskRange(coreimage::sample_t shape, coreimage::sample_t source, float4 bright, float4 colour,
                    float2 neutral, float invert) {
    float3 v = source.rgb - 0.5;
    float m = 1.0;
    if (bright.w > 0.5) {
        float s = max(bright.z, 0.005);
        if (bright.x > 0.0) m *= smoothstep(bright.x - s, bright.x, v.r);
        if (bright.y < 1.0) m *= 1.0 - smoothstep(bright.y, bright.y + s, v.r);
    }
    if (colour.w > 0.5) {
        float d = abs(atan2(v.b, v.g) - colour.x);
        d = min(d, abs(6.2831853 - d));
        m *= 1.0 - smoothstep(colour.y, colour.y + max(colour.z, 0.01), d);
        m *= smoothstep(neutral.x, neutral.y, length(v.gb));
    }
    if (invert > 0.5) m = 1.0 - m;
    m *= shape.r;
    return float4(m, m, m, 1.0);
}

/// Per-channel gain weighted by the mask, in log2 space: c · 2^(m · Δ). Linear light, so this
/// is a physical exposure / filtration change. Works on premultiplied values directly
/// (a gain commutes with premultiplication).
float4 negLocalGain(coreimage::sample_t s, coreimage::sample_t m, float3 dlog) {
    return float4(s.rgb * exp2(m.r * dlog), s.a);
}

/// Accumulates mask · v (signed, opaque) for negTone's `local` argument.
float4 negLocalAdd(coreimage::sample_t acc, coreimage::sample_t m, float3 v) {
    return float4(acc.rgb + m.r * v, 1.0);
}

/// Blend through a mask on γ 2.2 values, so a soft edge fades evenly to the eye.
float4 negLocalBlend(coreimage::sample_t base, coreimage::sample_t adjusted, coreimage::sample_t m) {
    if (base.a <= 0.0) return base;
    float3 a = spow(unpremul(base), float3(1.0 / 2.2)), b = spow(unpremul(adjusted), float3(1.0 / 2.2));
    return premul(spow(mix(a, b, m.r), float3(2.2)), base.a);
}

/// Red tint where the mask is on, for showing the mask.
float4 negMaskOverlay(coreimage::sample_t s, coreimage::sample_t m) {
    if (s.a <= 0.0) return s;
    float3 c = unpremul(s);
    c = mix(c, float3(0.85, 0.02, 0.02), 0.6 * clamp(m.r, 0.0, 1.0));
    return premul(c, s.a);
}


// MARK: Shadow cleaning (see ShadowCleaner)
// Images hold (luma, r − g, b − g), opaque. Each pyramid level is half the size of the one above.

/// Smooth enlargement ×2: `p` in pixels of the larger image.
static inline float3 pyramidUp(coreimage::sampler c, float2 p) {
    float2 q = p * 0.5;
    return 0.25 * (c.sample(c.transform(q + float2(-0.5, -0.5))).rgb + c.sample(c.transform(q + float2(0.5, -0.5))).rgb
                 + c.sample(c.transform(q + float2(-0.5, 0.5))).rgb + c.sample(c.transform(q + float2(0.5, 0.5))).rgb);
}

float4 negShadowSplit(coreimage::sample_t s) {
    float3 c = unpremul(s) * step(1.0e-6, s.a);
    return float4(0.25 * c.r + 0.5 * c.g + 0.25 * c.b, c.r - c.g, c.b - c.g, 1.0);
}

/// Half size with the binomial filter 1-3-3-1 (four bilinear taps).
float4 negShadowDown(coreimage::sampler s, coreimage::destination dest) {
    float2 p = dest.coord() * 2.0;
    float3 v = 0.25 * (s.sample(s.transform(p + float2(-0.75, -0.75))).rgb + s.sample(s.transform(p + float2(0.75, -0.75))).rgb
                     + s.sample(s.transform(p + float2(-0.75, 0.75))).rgb + s.sample(s.transform(p + float2(0.75, 0.75))).rgb);
    return float4(v, 1.0);
}

/// Detail² in units of the noise variance a + b · luma, averaged over 2 × 2 pixels. The larger of
/// the two colour differences stands for both, so a colour edge is kept or removed as a whole.
float4 negShadowPower(coreimage::sampler x, coreimage::sampler coarse, float3 a, float3 b,
                      coreimage::destination dest) {
    float2 p = dest.coord() * 2.0;
    float3 var = a + b * max(coarse.sample(coarse.transform(dest.coord())).r, 0.0);
    float3 sum = float3(0.0);
    for (int i = 0; i < 4; i++) {
        float2 q = p + float2(i % 2 == 0 ? -0.5 : 0.5, i < 2 ? -0.5 : 0.5);
        float3 d = x.sample(x.transform(q)).rgb - pyramidUp(coarse, q);
        sum += d * d / var;
    }
    sum = min(sum * 0.25, float3(1.0e4));       // fits half float
    return float4(sum.x, max(sum.y, sum.z), 0.0, 1.0);
}

/// One level back up: clean coarser level + detail · Wiener gain.
float4 negShadowShrink(coreimage::sampler x, coreimage::sampler coarse, coreimage::sampler clean,
                       coreimage::sampler power, float2 strength, coreimage::destination dest) {
    float2 p = dest.coord();
    float3 d = x.sample(x.transform(p)).rgb - pyramidUp(coarse, p);
    float2 v = max(pyramidUp(power, p * 0.5).xy, float2(1.0e-4));
    float2 k = clamp(1.0 - strength / v, 0.0, 1.0);
    return float4(pyramidUp(clean, p) + d * k.xyy, 1.0);
}

/// Back to linear RGB, minus the stray light, with the original alpha.
float4 negShadowJoin(coreimage::sample_t v, coreimage::sample_t original, float3 veil) {
    float g = v.r - 0.25 * (v.g + v.b);
    return premul(float3(g + v.g, g, g + v.b) - veil, original.a);
}

/// White Gaussian noise, a hash of the pixel position: the same pixel gets the same value in the
/// preview, the loupe and the export. seed: x = photo, y = field.
float4 negGrainNoise(float2 seed, coreimage::destination dest) {
    int2 p = int2(floor(dest.coord()));
    uint3 v = uint3(uint(p.x), uint(p.y), uint(seed.x) + (uint(seed.y) << 16));
    v = v * 1664525u + 1013904223u;                                   // PCG3D (Jarzynski, Olano)
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    v ^= v >> 16u;
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    uint3 w = v * 1664525u + 1013904223u;
    w.x += w.y * w.z; w.y += w.z * w.x; w.z += w.x * w.y;
    w ^= w >> 16u;
    w.x += w.y * w.z; w.y += w.z * w.x; w.z += w.x * w.y;
    float3 a = (float3(v >> 8u) + 0.5) / 16777216.0;                  // Box–Muller
    float3 b = float3(w >> 8u) / 16777216.0 * 6.2831853;
    return float4(sqrt(-2.0 * log(a)) * cos(b), 1.0);
}

/// One direction of a Gaussian blur of white noise, scaled so the variance stays 1.
float4 negGrainBlur(coreimage::sampler s, float2 dir, float sigma, float radius, coreimage::destination dest) {
    float2 p = dest.coord();
    float3 sum = float3(0.0);
    float power = 0.0;
    int r = int(radius);
    for (int i = -r; i <= r; i++) {
        float w = exp(-0.5 * float(i * i) / (sigma * sigma));
        sum += w * s.sample(s.transform(p + float(i) * dir)).rgb;
        power += w * w;
    }
    return float4(sum / sqrt(power), 1.0);
}

/// Adds film grain to the finished picture. Real grain is a constant wobble of the negative's
/// density (measured: the same from thin to dense), which the print curve then flattens towards
/// black and white. So: c · exp(slope · n), with the slope of the standard base curve at the
/// brightness c, written with c itself (see filmicTone; shoulder 0.3, toe 0.45, black 2.2 D).
/// p: weights of the fine and coarse blobs, strength, 1 = black & white.
float4 negGrain(coreimage::sample_t s, coreimage::sample_t fine, coreimage::sample_t coarse, float4 p) {
    float3 n = fine.rgb * p.x + coarse.rgb * p.y;
    // Ektar's layers wobble partly together: R–G 0.60, G–B 0.41, R–B 0.18 (Cholesky factor).
    n = float3(n.x, 0.6 * n.x + 0.8 * n.y, 0.18 * n.x + 0.3775 * n.y + 0.9084 * n.z);
    // RMS in ln units of the positive, after the inversion has evened out the layers' contrast.
    n = p.w > 0.5 ? float3(0.0281 * n.y) : n * float3(0.0226, 0.0281, 0.0378);
    float3 c = srgbTo2020(unpremul(s));
    float3 v = clamp(c, float3(1.0e-6), float3(1.0));
    float3 slope = 1.15 * (1.0 - pow(v, float3(1.0 / 0.3)))
                 * max(1.0 - pow(0.0063096 / v, float3(1.0 / 0.45)), float3(0.0));
    return premul(rec2020ToSRGB(c * exp(p.z * slope * n)), s.a);
}

// MARK: - Colour fringes (see FringeCorrector)

static inline float3 fringeCubic(coreimage::sampler src, float2 p, float2 size) {
    float2 lo = float2(0.5), hi = size - 0.5;
    float2 b = floor(p - 0.5) + 0.5, f = p - b;
    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f)), w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f)), w3 = f * f * (-0.5 + 0.5 * f);
    float wx[4] = { w0.x, w1.x, w2.x, w3.x }, wy[4] = { w0.y, w1.y, w2.y, w3.y };
    float3 sum = float3(0.0);
    for (int j = 0; j < 4; j++) {
        for (int i = 0; i < 4; i++) {
            float2 q = clamp(b + float2(float(i) - 1.0, float(j) - 1.0), lo, hi);
            sum += wx[i] * wy[j] * src.sample(src.transform(q)).rgb;
        }
    }
    return sum;
}

/// Moves the camera's red and blue back onto its green. place: lens centre in pixels, pixels per unit.
/// a = linear sRGB -> camera RGB (rows), b = back.
float4 negFringeFix(coreimage::sampler src, float3 red, float3 blue, float3 place, float2 size,
                    float3 a0, float3 a1, float3 a2, float3 b0, float3 b1, float3 b2,
                    coreimage::destination dest) {
    float2 p = dest.coord();
    float2 d = p - place.xy;
    float r2 = dot(d, d) / (place.z * place.z);
    float3 c;
    c.r = dot(a0, fringeCubic(src, p - (red.x + r2 * (red.y + r2 * red.z)) * d, size));
    c.g = dot(a1, src.sample(src.transform(p)).rgb);
    c.b = dot(a2, fringeCubic(src, p - (blue.x + r2 * (blue.y + r2 * blue.z)) * d, size));
    return float4(dot(b0, c), dot(b1, c), dot(b2, c), 1.0);
}

float4 negFringeLog(coreimage::sample_t s, float3 a0, float3 a1, float3 a2) {
    float3 c = float3(dot(a0, s.rgb), dot(a1, s.rgb), dot(a2, s.rgb));
    return float4(log2(max(c, float3(1.0e-3))), 1.0);
}
float4 negFringeBand(coreimage::sample_t fine, coreimage::sample_t large) {
    return float4(fine.rgb - large.rgb, 1.0);
}
/// 1 where nothing is clipped or nearly black.
float4 negFringeMask(coreimage::sample_t s, float3 a0, float3 a1, float3 a2) {
    float3 c = float3(dot(a0, s.rgb), dot(a1, s.rgb), dot(a2, s.rgb));
    float top = max(c.r, max(c.g, c.b));
    float ok = top < 0.8 && max(c.g, min(c.r, c.b)) > 0.004 ? 1.0 : 0.0;
    return float4(ok, ok, ok, 1.0);
}

}
}
