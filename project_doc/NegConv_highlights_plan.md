# NegConv 1.1 — local highlight recovery + positive-mode noise reduction

## 1. Local (edge-aware) Highlights / Shadows — negatives and positives

**Problem.** Up to 1.0 the Highlights / Shadows sliders pick their exposure change from each
pixel's *own* luminance. That is a global tone curve: a bright sky gets darker, but every
cloud texture inside it is squeezed onto a flatter part of the curve, so it looks dull and
recovers little.

**Fix: local tone mapping with a self-guided filter.** The weight is computed from a smooth,
edge-preserving *brightness map* instead of the pixel itself:

1. `ev = log2(Y / 0.18)` of the linear image after exposure × WB (Y = Rec.709 luminance).
2. Guided filter (He et al. 2010) of `ev`, guided by itself, Gaussian windows:
   `mean = G(ev)`, `var = G(ev²) − mean²`, `a = var / (var + ε)`, `b = (1 − a)·mean`,
   `base = G(a)·ev + G(b)`.
   Flat areas (var ≪ ε) are averaged → texture is ignored; strong edges (var ≫ ε) keep
   `a ≈ 1` → the map follows the edge, so a dark building against the sky gets no halo.
3. The same weights as before (highlights: smoothstep 0 … +2.5 EV, shadows: Gaussian at −2.5 EV,
   max ±1.5 EV) are evaluated on `base`, and the resulting gain is applied to R, G, B alike.
   Inside the sky the gain is nearly constant, so local contrast (cloud detail) is kept while
   the whole region moves down.

Parameters: σ = 1.5 % of the framed image's long edge (the same relative size in preview,
loupe, thumbnails and export, so they match), ε = 0.05 EV² (0.3 left a visible light rim around a bright hat against a bright sky in the D810 test frame; 0.03–0.05 is clean).
Cost: one 2-channel kernel, two Gaussian blurs and the existing tone kernel; only when a
slider is non-zero.

Placement: unchanged — inside `negTone`, in linear light after exposure/WB and local layers,
before the paper / base curve. Recipes keep the same fields; frames already edited with
non-zero Highlights / Shadows will look a little different (stronger, more detail).

**Not done:** clipped-channel reconstruction. Apple's RAW decoder already reconstructs
single-channel clipping and our decode keeps values above 1.0 (extended linear, no tone curve),
so the extra headroom is already there for the slider to pull down.

## 2. Noise reduction — positive (digital) frames only

Two sliders, Luminance and Colour (0–100), mapped to CIRAWFilter's
`luminanceNoiseReductionAmount` / `colorNoiseReductionAmount`. They act in the RAW decoder
(before demosaic output is frozen), which is where Apple's NR works best. Stored per frame in
the recipe (`denoise`), passed through `DecodeSettings.forFrame`, so a change re-decodes like the
RAW white balance does. Negatives always decode with NR off (grain is the image). Default 0 = the
current linear decode. Judge at 1:1: the scaled preview decode shows less noise anyway.
Copied / pasted / saved in presets together with Sharpening.
