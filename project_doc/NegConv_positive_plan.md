# NegConv — Positive mode (digital photos) · plan & status

_2026-12-13 · version 0.99 (build 14), test pre-release_

## Goal
Edit ordinary digital NEFs (D810 / D750 shots, not film scans) with the same NegConv tools and the same Metal pipeline, by skipping the film-specific steps. Kept deliberately small: no catalog, no AI masks, no lens database.

## Scope (agreed)
1. **Per-frame mode: Negative / Positive** (`EditRecipe.source`), stored in the sidecar. Segmented control at the top of the inspector, **Roll ▸ Set Whole Roll to Positive/Negative**, Image menu item, paste option.
2. **Skip film-base division and inversion** for positive frames (`Pipeline.inverted(_, recipe)` passes the decode through). Inversion and Roll sections are hidden; roll analysis ignores positive frames.
3. **As-shot white balance** from the RAW file, in the RAW decoder (camera space, before the colour matrix), with per-frame Kelvin / tint, presets and "As Shot" reset (`EditRecipe.rawWhiteBalance`, nil = as shot; `DecodeSettings.forFrame`). The existing Temperature/Tint in Exposure & WB stay as fine trims; the WB picker works too.
4. **Default base look**: switching to Positive turns on the paper stage with `Paper.digital` (filmic curve: grade 1.15, shoulder 0.30, toe 0.45, black D 2.2, +0.6 EV offset into the curve). Shown as **Base Curve** in positive mode, fully editable, Reset returns to the digital default. "Before" (\) keeps the base curve.
5. **Highlights / Shadows** sliders (both modes) in Exposure & WB.
6. **Export metadata**: positive frames keep the camera's own EXIF (exposure, lens, dates, GPS, IPTC) instead of the analog roll data; roll photographer/copyright override when set.

Not in this step: star ratings / culling (possible step two), noise reduction, lens corrections, local (halo-free) highlight/shadow recovery.

## Colour-science notes
- **Decode stays linear.** Same CIRAWFilter settings as for negatives (no boost curve, no NR, no sharpening, no local tone map, gamut mapping off). Only WB differs. So every downstream tool (layers, levels, curves, mixer) behaves the same in both modes, and exposure is a true linear gain.
- **Why WB in the decoder.** A Kelvin/tint change in CIRAWFilter is applied to camera RGB before the camera matrix, which is correct for large shifts (tungsten ↔ daylight). The Tone temperature/tint (a gain in linear sRGB after the matrix) is only right for small trims, so it stays as a trim.
- **Base curve** = the paper model: log-log straight line of slope *grade* through mid-grey, softplus shoulder into white, softplus toe into black, same curve on R, G, B (neutrals stay neutral, saturated highlights desaturate slightly as they roll off, like film). The +0.6 EV offset lifts a camera's linear mid-grey (metered grey lands ≈ 3–3.5 EV below sensor clip, ≈ 0.10–0.12 linear) to ≈ 0.18. **Estimated, not yet fitted**: the plan was to fit it against Apple's default rendering, but the Xcode snippet runner cannot read files in the sandboxed app. Tune after the test release.
- **Highlights / Shadows** (in `negTone`, after exposure/WB gain, before the base curve): one gain per pixel on R, G, B together (hue and saturation ratios kept), driven by luminance in EV from mid-grey. Highlights weight = smoothstep(0, +2.5 EV), Shadows weight = Gaussian at −2.5 EV, σ 1.8 EV; ±1.5 EV max. Both weights are flat enough that the curve stays monotonic over the whole slider range (no tonal reversals). Global, not local: cheap, no halos, but less "HDR" than Lightroom's local versions.

## Pitfalls to watch in testing
- Default brightness/contrast of the base curve per camera (D750 has less highlight headroom than D810).
- High-ISO files: no noise reduction in the linear decode.
- Large digital folders: thumbnails are the camera's embedded JPEG until a frame is edited (fast), but there is no rating/culling yet.
