# NegConv

Native macOS app for converting camera-scanned colour negatives (Nikon NEF, Canon CR2/CR3, Fujifilm RAF) into positives — developed on a Nikon D810 / D750. Non-destructive: every edit lives in a JSON sidecar next to the RAW file; roll-wide settings live in `NegConv Roll.json` in the roll folder.

> **A note before you start**
>
> NegConv was vibe-coded together with Claude (Anthropic's AI) and was built for my own film-scanning workflow. You're very welcome to use it, fork it or borrow ideas from it, but please keep in mind that I'm an electrical engineer, not a professional software developer :) It works well for me, but it comes with no warranty. Keep backups of your RAW files and expect the occasional rough edge.

<a href="https://youtu.be/_dNfgRTRb_s"><img src="https://img.youtube.com/vi/_dNfgRTRb_s/maxresdefault.jpg" alt="Watch the NegConv video on YouTube" width="640"></a>

▶ [Watch the NegConv video on YouTube](https://youtu.be/_dNfgRTRb_s)

![App Window](readmepic/app_window.png)

## Install
1. Download the latest `NegConv-<version>-<build>.zip` from [Releases](../../releases) (macOS 14 or newer; Apple Silicon only since 1.6, version 1.5 also runs on Intel).
2. Unzip it and drag **NegConv.app** to **Applications**.
3. The app is not signed with an Apple Developer ID, so macOS will block it on first launch ("app is damaged" or "cannot be verified"). Remove the quarantine flag once in Terminal:
   ```bash
   xattr -dr com.apple.quarantine /Applications/NegConv.app
   ```
   Or, without Terminal: try to open the app, then go to **System Settings → Privacy & Security** and click **Open Anyway**.
4. Open NegConv and choose a folder of RAW scans with **⌘O**.

## Documentation
- Spec and status: [`project_doc/NegConv_spec.md`](project_doc/NegConv_spec.md)
- How the conversion maths works (what each slider does): [`project_doc/NegConv_math.md`](project_doc/NegConv_math.md)

## Build & run
- Open `NegConv.xcodeproj` in Xcode 27.2+ and press ⌘R. Requires macOS 14+.
- `Sources/` is a synchronized folder: any `.swift` / `.metal` file placed there is part of the target.
- `xcode-select -p` must point to `/Applications/Xcode.app/Contents/Developer`.

Already configured in the project: Swift 5 mode, default actor isolation `nonisolated`, App Sandbox with user-selected read/write, Metal `-fcikernel` (compiler + linker), ad-hoc signing ("Sign to Run Locally").

### Copy for another Mac
```bash
./build_release.sh          # → dist/NegConv-<version>-<build>.zip (Apple Silicon only since 1.6)
```
Current version: **1.12** (build 30). On the other Mac: unzip → Applications → first launch: System Settings → Privacy & Security → **Open Anyway** (or `xattr -dr com.apple.quarantine /Applications/NegConv.app`). Bump `MARKETING_VERSION` for new versions.

## Workflow (per roll)
The inspector runs top → bottom in this order.
1. **⌘O** open the roll folder. **G** shows the roll as a contact sheet (grid) in place of the preview, **E** (or double-click / Return on a tile) goes back to editing; arrows move between frames. Unedited frames show the camera's embedded negative, edited ones a small positive that follows your edits. Keep RAW Decode settings fixed for the whole roll (top of the inspector, collapsed). **⌘I** Roll Info: camera, lens, film stock, box ISO / shot-at EI, development, date, location, credits — this (not the scan camera) goes into the exports.
2. Rotate (**⌘[ ⌘]**), flip (**⌘F**), straighten (**L**, draw along a horizon/vertical), crop (**C**, Return to apply) — crop inside the image, excluding rebate and sprocket holes. Lock a print ratio in the crop bar (3:2, 4:3, 6×4.5, 5:4, 7:5, 1:1, 16:9; remembered across frames, ↔ swaps landscape/portrait); opening Crop snaps a frame to the locked ratio.
3. **W** sample the film base on one frame: drag a box on clear rebate (not on sprocket holes). Then **Use for Whole Roll** — every frame without its own sample uses it. Then **Neutralise Base** (RAW Decode section): sets decode temperature/tint so the base decodes grey — much cleaner blue channel in dense skies (fewer speckles). Do it once per roll, before Analyse Roll.
4. Crop the other frames (paste crop with ⇧⌘V if the holder didn't move), then **Analyse Roll** in the Roll section (~2 s per frame). Exclude blank frames / test shots (**Exclude frame**, or right-click in the list).
   Points: **Roll colour** (default for new frames) = the colour balance of the roll's greys, fitted to each frame's range so no channel clips (rolls analysed before this version keep the old median balance until Re-analyse) → neighbouring frames match, a sunset stays a sunset. **Neutral** = finds the greys in this frame and makes them neutral from shadows to highlights; with little grey it falls back to the roll's balance, else to Frame. **Frame** = each frame's own percentiles (old behaviour). **Roll** = identical points for the whole roll. Editing a density slider switches to manual.
   **Single frame** (top of Inversion): converts one negative on its own, with nothing from the roll and no base sample needed. Crop out the rebate first.
   **Colour space**: new frames are inverted in Rec. 2020 primaries (calmer strong reds); frames edited before stay on sRGB (old). Exports are unchanged: JPEG sRGB, TIFF Adobe RGB. Rolls analysed before need **Re-analyse** for Rec. 2020 frames.
5. Exposure & white balance: **⇧W** click something neutral, then Exposure. **Contrast** (since 1.6) works around mid-grey, before the paper / base curve, with the same strength as a layer's Contrast. **Clarity** (since 1.7) raises local contrast in medium-size detail such as branches, ridges and clouds, without halos at strong edges; below 0 it softens. Both work on negatives too.
   **Smart Auto** (**⌘U**, digital photos, since 1.6): sets Exposure, Highlights, Shadows and the master black level (since 1.7 also the white level) as a starting point; everything else stays as it is and **⌘Z** takes it back.
   **Layers** (right below): local exposure / colour, like burning and dodging under the enlarger — the graduated ND you didn't have on the camera. **+ Gradient**: drag ● (full effect) and ○ (fade end) on the image, ◆ or the dashed midline moves it. **+ Radial**: ◆ move, ● size & angle, ○ width, Feather slider, **Outside** for a vignette. **+ Full** (since 1.6): the whole picture. **Brightness** and **Colour** (since 1.6) narrow any mask, e.g. to the dark parts of a gradient or only the blue sky: turn one on, click the photo with its eyedropper, fine-tune range and softness. Brightness is 0–100 as seen after the general Exposure; both are measured before any layer, so a layer never moves its own mask. Per layer: Exposure, Contrast, Clarity (since 1.7), Highlights, Shadows, Temperature, Tint, Saturation, its own Curve (end points = black / white levels), Opacity. **M** shows the mask in red. Applied in linear light right after the inversion, before the paper curve, so a burned-in sky rolls off naturally. Masks stay on the film through rotate / flip / straighten / re-crop; paste them to other frames with the **Layers** option of ⇧⌘V.
6. Paper: turn on **Print on paper** for a print look — Grade (Soft/Normal/Hard) sets contrast around mid-grey, highlights roll off instead of clipping, Surface/Paper black sets how deep blacks go (matte = lifted). Brightness stays on Exposure.
7. Levels: per channel, then RGB — trims on the print. **Auto RGB Black / White / Both**: darkest channel just to black, brightest just below clipping (midtone unchanged).
   Curves: RGB / R / G / B. Click to add a point (it lands on the curve), drag to move (hold ⇧ for fine), drag a point off the graph to remove it (red ring) or use −; end points move like levels black/white. In/Out shown 0–255. Histogram of the result behind the graph (View ▸ Histogram Above Inspector shows a larger one), other channels' curves shown faintly.
8. Colour mixer: **⌥⌘M** click a colour (e.g. the sky) and shift its hue / saturation / luminance. Works in B&W too (it runs before Presence).
   **Black & White** (digital photos, since 1.9): colour filters like glass in front of the lens (Yellow, Orange, Red, Green, with Strength), mixed from the linear channels before the tone stage, plus a brightness slider per colour. The hand button (**⌥⌘M**) sets those by dragging up or down on the photo. Colour mixer and Presence are hidden while it is on.
9. Presence: **Vibrance** lifts muted colours (skin protected), **Saturation** scales all colour; both keep brightness (OkLab). Saturation −100 = B&W.
   Sharpen: luminance-only unsharp mask, applied last. **Amount** (0–300 %), **Radius** in full-resolution pixels (≈ 0.6–1 for D810, 0.8–1.2 for D750), **Threshold** (levels; raise it if grain gets gritty). Judge it at 1:1 (tap Z / hold ⌥) — the fitted preview only approximates it.
   Check your work: hold **\** for **before** (the plain inversion — crop, spots, base and points kept; exposure/WB, paper, levels, curves, mixer, presence, sharpening reset). Press **J** for the **clipping overlay**: red = will export as pure white, blue = pure black, magenta = both — tested in the export colour space (Adobe RGB for TIFF, sRGB for JPEG), so out-of-gamut colours show too.
   Match frames: once one frame looks right, pin it as **reference** (**⇧R**, Reference section). On the next frames show it **side by side** (**⌥⌘R**) or hold **R** to flash it in place, and use **Match WB to Reference** (**⇧⌥⌘W**) to copy its colour balance (neutral midtones; exposure untouched).
10. Dust: **Q**, click specks; **drag to paint** along hairs/scratches; **⇧-click** draws a straight stroke from the last spot (hold ⌥ for the 100 % loupe, space+drag pans at 1:1).
    Per frame (Shooting Data section, near the bottom): date & time, aperture, shutter (`1/125`, `2s`), lens, focal length, caption — empty fields use the roll info.
11. **⇧⌘C** copy settings → next frame **⇧⌘V** (choose what to paste, or Paste to All Frames). **⇧⌘S** saves the settings as a named **development preset** (e.g. per film stock) with the same group checkboxes; **Edit → Apply Preset** / **Apply Preset to Whole Roll**. Presets are JSON files (Edit → Show Presets Folder), renamed or deleted in Finder.
12. **⌘E** export frame / **⇧⌘E** export roll / **⌥⇧⌘E** export picks (**P** flags a frame, **Picks Only** under the list hides the rest). The first export of a roll asks for a folder (a subfolder named after the roll is created inside, optional) and later exports of that roll go there; **Change Folder…** on the status bar picks another. Or set "Next to the RAW files" (`NegConv Export/`) in **⌥⌘E**. **Export presets** (Master TIFF 16-bit, Web JPEG 2048, your own) switch format/quality/size in one click from the Export menu. If files with the same names are already in the folder, NegConv asks once for the whole export: **Keep Both** (new files get `_BW` for black & white, otherwise `-2`, `-3`…), **Replace** or Cancel.
13. **File → Clean Up Roll…** (since 1.8, when you are done): moves the frames you didn't pick out of the roll folder with their edit files, into a `_rejected` subfolder (check it in Finder, then delete it) or to the Trash. The window shows what goes and stays and the space it frees; **P** rescues a frame. The RAW frames of a picked panorama stay without being picked; an unpicked panorama goes with its frames.

## Digital photos (Positive mode)
NegConv can also edit ordinary digital RAW photos, not only film scans. Open the folder, then pick **Positive** at the top of the inspector (or **Roll ▸ Set Whole Roll to Positive** for the whole folder). For a positive frame:
- No film base and no inversion: the Inversion and Roll sections disappear.
- **RAW White Balance** (top of the inspector): the camera's as-shot white balance, adjustable in Kelvin / tint, with presets and **As Shot**.
- **Base Curve** (the Paper section) is on by default: a filmic curve so the linear RAW doesn't look flat. Tweak contrast / roll-off or Reset.
  Switch **Standard / Slide / AgX** at its top. **Slide** (since 1.7): steep middle tones, deep blacks and slightly stronger colour, like slide film — expose for the lights or for the darks. **AgX** tone mapping (as in Blender): bright saturated colours fade smoothly to white instead of shifting hue or clipping. Looks: Base, Punchy, Golden.
- **Highlights / Shadows** in Exposure & White Balance (these work for negatives too). Since 1.1 they work locally, on an edge-aware brightness map, so a bright sky gets darker while its texture keeps its contrast, without halos.
- **Colour space** (Base Curve section): new and unedited photos use **Rec. 2020**. The base curve and colour mixer then work in a wide gamut, Highlights at −100 brings everything the sensor recorded back below white at any exposure, and colours are fitted softly into the export's colour space (the preview shows the chosen export format). Photos edited before 1.5 stay on **sRGB (old)** and keep their look; switch them one by one or with **Use for Whole Roll**.
- **Remove colour fringes** (since 1.9, Lens section, above Noise Reduction): corrects lateral chromatic aberration. The lens is measured in the photo itself (or in all frames of a panorama together) with a free optical centre, so shift lenses work; red and blue are then moved back onto green in approximate camera RGB, in panoramas before stitching. Measured once per photo and cached. Positive frames only. The Black & White section has the same switch.
- **Noise Reduction** (above Sharpen): Apple's RAW luminance and colour noise reduction, applied in the decoder. Positive frames only.
- **Film Grain** (below Sharpen): generated grain measured on Ektar 100 scans, not a texture. **35 mm** or **645** sets its size in the picture, Strength 100 % is the real thing. Strongest in the midtones, gone in black and white. It is sized relative to the whole frame, so it looks the same at any resolution, and is applied before an export is downsized.
- **Versions**: **⌘D** (or right-click → **New Version**) makes another version of a photo or panorama with edits of its own, e.g. colour and black & white, without duplicating the RAW file. It starts with the current edits and exports as `<name> v2`. Right-click → **Move Version to Trash** removes it.
- **Panoramas**: select one of the overlapping frames and press **⇧⌘P** (or right-click → **New Panorama…**), check the ticked frames (2 to 9, one camera), **Create Panorama**. It appears in the list as one photo that is stitched from the RAW data in linear light *before* any edit, so it has the same editing range as a single NEF, and exports like one. Made for shift-lens frames (rows, columns, grids); small camera turns work too, wide turns don't (no cylindrical projection).
- Everything else is the same: crop, layers, levels, curves, colour mixer, presence, sharpening, spots, copy/paste, export. Exports keep the photo's own EXIF (camera, lens, exposure, date, GPS).

Scans converted elsewhere (Capture One, Lightroom, older NegConv) carry the *scanning* camera's EXIF. **File → Retag Exported Photos…** rewrites the metadata of a folder of JPEG / TIFF exports so they describe the analog shot instead:
- Rolls are taken from file names `<date>_<camera code>_<film>_<roll#>_<frame#>` (e.g. `2026-10-22_FEa_Portra160_1131_07.jpg`; date and camera code optional). Other files go to "Other files", unticked when the folder has roll frames.
- Each roll is pre-filled: camera code → make/model (remembered once you set it), film code → stock and box ISO (`Portra160` → Kodak Portra 160, ISO 160), roll date from the name, camera code as keyword. Edit the rest (lens, development, location, credits) in the roll panel; per-frame f-stop, shutter, lens, date and caption in the table.
- **All** existing metadata is removed — scan camera, lens, serial, exposure, the XMP and IPTC copies, GPS, captions/copyright left by converter presets, the embedded preview — and replaced by the same analog fields as a NegConv export. The image data is copied unchanged (no re-compression); each file is read back and gets ✓ only if no scanner model/serial/lens text is left and (JPEG) the compressed image is byte-identical.
- Write copies to `Retagged/` (default) or replace the originals (asks first). The edits are kept in `NegConv Retag.json` in the folder.

## Keyboard reference
| Keys | Action |
|---|---|
| ⌘O | Open roll folder |
| C L W ⇧W Q | Tools (single keys, as in Capture One; ignored while typing in a field; press again to leave the tool) |
| G / E | Grid (contact sheet) / loupe — in the grid: arrows move, Return or double-click edits |
| ⌘[ / ⌘] | Rotate left / right |
| ⌘F | Flip horizontal |
| C, Return | Crop, apply crop |
| L | Straighten (draw line) |
| W | Sample film base |
| ⌘\ | Show negative / positive |
| hold \ | Before (plain inversion) |
| J | Clipping overlay on/off (red highlights, blue shadows, magenta both) |
| ⇧R | Pin current frame as reference |
| hold R | Flash the reference in place of this frame |
| ⌥⌘R | Reference side by side |
| ⇧⌥⌘W | Match white balance to reference |
| ⇧W | White-balance picker |
| ⌥⌘M | Colour-mixer picker |
| M | Layers: show / hide the mask (opens the Layers tool on frames that have layers); ⌫ delete layer, Return / Esc done |
| Q | Spot removal — click = spot, drag = brush stroke, ⇧-click = straight stroke, `[` `]` size, ⌫ delete, Return done |
| Space + drag | Pan the 1:1 view (any tool; in the spot tool plain drag paints) |
| hold Z or ⌥ | Loupe at cursor (⌥ + scroll/pinch or +/− for 100/200/400 %) |
| tap Z, ⌘1, double-click | 1:1 view (drag/scroll to pan, pinch or +/− to zoom, Esc to fit) |
| + / −, pinch | Zoom: 50 / 70 / 85 % of fit, fit, then 100 / 200 / 400 %. Below fit, swatches set the background: white, mid grey, dark grey, black (also View → Background) |
| I | Photo info on the picture: camera, focal length, exposure, date, file name, picked / panorama / part of one / version (also View → Photo Info; never in exports). On film: Roll Info + Shooting Data, and the scan on its own line |
| P | Pick / unpick the frame (list, grid and editor) |
| ⇧⌘C / ⇧⌘V | Copy / paste settings |
| ⇧⌘S | Save settings as preset |
| ⇧⌘⌫ | Reset frame: clear all its adjustments, keep mode, shooting data and roll settings (⌘Z undoes it) |
| ⌘E / ⇧⌘E / ⌥⇧⌘E / ⌥⌘E | Export frame / roll / picks / export settings |
| ⌘I | Roll Info (shooting data for the whole roll) |
| Esc | Exit current tool |
| ⌘? | Help window (this workflow + keyboard reference, in the app) |
| Sliders | Drag = relative; hold ⇧ = 10× finer (any time, no jump) · click track = jump · double-click slider or title = reset |
| Slider value | Drag the number to scrub (⇧ fine) · click to type (Return / Esc, ↑↓ step, ⇧↑↓ ×10) |
| Inspector edge | Drag to widen the panel (300–560 pt) for longer sliders |

## Files
- `<name>.NEF.negconv.json` (or `.CR3`, `.RAF`, …) — per-frame recipe (incl. per-frame shooting data) + roll decode settings (autosaved).
  Since 1.11 both name the version of Apple's RAW decoder in use (`rawVersion`), so a macOS update that switches to another decoder doesn't change finished edits: digital photos and Single frames keep their own, the other negatives their roll's. Edits without one get the version macOS uses by default for the camera (not always the highest one it has) when their folder is opened. If this Mac doesn't have the version, the next newer one is used, else the default one. The inspector shows a note with **Use Current** when a photo isn't on the default version.
- `<name> v2.negcopy` — another version of a RAW file: just the name of the RAW file, which has to stay next to it. Its edits are in `<name> v2.negcopy.negconv.json`. A version of a panorama is a second `.negpano`.
- `<first>-<last>.negpano` — a panorama: which RAW frames, how they fit (homography + exposure match), canvas size. No pixels; the RAW files have to stay next to it. Its edits are in `<name>.negpano.negconv.json`.
- `NegConv Roll.json` — roll decode settings (authoritative), roll base (frame, area, RGB), excluded frames, picks, reference frame, roll info (shooting data), roll analysis (pooled points + per-frame fingerprints for the "out of date" check).
- `_rejected/` — frames moved out by Clean Up Roll, each with its edit file (`_rejected 2` if the names are already there).
- `NegConv Retag.json` (in a folder of exports) — roll info and per-frame overrides of the Retag window.
- Thumbnails of edited frames are cached in `~/Library/Containers/<app>/Data/Library/Caches/…/Thumbnails/` (safe to delete).
- `<export folder>/<roll>/<name>.tif|jpg` (or `NegConv Export/` next to the RAWs) — exports. TIFF: 16-bit RGB, Adobe RGB (1998), uncompressed. JPEG: 8-bit sRGB. Both carry the analog shooting data: Make/Model/Lens/ISO (EI)/f/shutter/date taken, description + IPTC caption (caption — film — development — notes), IPTC keywords (film stock + yours), location, artist, copyright, local time-zone offsets; the scan only as Software, DateTimeDigitized and "Scan of <NEF>" in the user comment.

## Code map
| File | Role |
|---|---|
| `RawDecoder.swift` | Neutral linear CIRAWFilter decode (preview frozen RGBAh, small decode for analysis, export fresh full-res) |
| `RawVersions.swift` | Versions of Apple's RAW decoder: which exist for a camera, what is written to and read from edits, fallback, the inspector note |
| `FrameVersion.swift` | Versions of a photo: `.negcopy` files, numbering, list order |
| `Panorama.swift` | `.negpano` model, building (spanning tree of matched pairs, reference frame, largest full crop), two-band seam blending on the GPU (`negPanoWarp`, `negPanoDetail`, `negPanoTones`, `negPanoMerge`) |
| `PanoramaAligner.swift` | Pair matching: coarse correlation → sub-pixel patch matching → RANSAC homography; exposure offset from the overlap |
| `FringeCorrector.swift` | Colour fringes: patch-wise shift of red and blue against green, robust radial fit with a free centre per frame, correction kernel (`negFringeFix`), cache of measured profiles |
| `PhotoInfoOverlay.swift` | Photo info (I): camera data of the RAW file, film notes, marks |
| `PanoramaSheet.swift` | Choose-frames window |
| `BlackWhite.swift` | Black & white: filters and colour brightness (`negBlackWhite`), inspector section, drag on the photo |
| `CleanUp.swift` | Clean Up Roll: what stays and goes (`CleanUpPlan`), moving files with their edit files (`CleanUpMover`) |
| `CleanUpSheet.swift` | Clean Up Roll window |
| `Pipeline.swift` | Pure image pipeline: spots (discs + brush strokes) → orient → straighten → crop → invert → tone (gain, paper, levels) → curves → colour mixer → presence → sharpen; `Polyline` helpers; fit layout; kernel loading |
| `NegKernels.metal` | `negInvert`, `negTone`, `negCurves` (LUT sampler), `negColorMix`, `negPresence` (OkLab), `negSharpLuma` + `negSharpen` (luminance unsharp mask), `negClip` (clipping overlay) (all premultiplied-alpha safe) |
| `Curves.swift` | Curves model (tolerant decoding), monotone cubic spline, 1024-entry LUT baking + cache |
| `CurvesEditor.swift` | Curves inspector section and graph editor |
| `Analyzer.swift` | Base average, density percentiles and density histograms, histogram, grey-world (Match WB), clone-source search (discs and strokes) |
| `Roll.swift` | Roll file (`RollBase`, `RollAnalysis`, reference), density-histogram pooling/percentiles, `PointResolver` (Frame / Neutral / Roll / Roll colour), stable fingerprints |
| `NeutralAxis.swift` | Neutral axis: robust fit of red and blue density against green over a frame's greys, and the roll's median axis |
| `EditRecipe.swift` | Recipe model (decode, geometry, inversion incl. point source, tone, paper, presence, sharpen, colour, spots) + tolerant decoding |
| `AppModel.swift` | App state, tools, loupe/1:1, space-pan, brush painting, autosave, roll base & roll analysis, before/after & clipping, reference frame (render, flash, Match WB), export orchestration |
| `Exporter.swift`, `ExportSettings.swift` | Full-res render (RGBAf) and TIFF/JPEG writing; resolves roll points at export; export settings, presets and destination |
| `ExportNaming.swift` | File names of an export: suffixes, and the Keep Both / Replace question |
| `DevPresets.swift` | Development presets (JSON files in Application Support), Save Preset sheet, shared paste-option toggles |
| `InspectorTint.swift` | Optional colour-coded inspector section headers |
| `ShootingData.swift` | `RollMetadata`, `FrameMetadata` (tolerant decoding, shutter parsing), `ExportMetadata` (EXIF/TIFF/IPTC dictionary for exports) |
| `ShootingDataViews.swift` | Roll Info sheet (`RollMetadataSections`, shared with Retag), Shooting Data inspector section |
| `Sidecar.swift` | JSON sidecar load/save |
| `PreviewView.swift` | MTKView renderer, loupe & 1:1 magnification |
| `ContentView.swift` (incl. `ReferencePane`), `Inspector.swift` (incl. `ReferenceSection`), `*Overlay.swift`, `Histogram.swift` | UI |
| `OpenRecipe.swift` | The open frame's recipe in separately observed parts: menus, toolbar and inspector read this, never `AppModel.recipe`, so a slider step redraws only its own section |
| `InspectorGroup.swift` | Inspector blocks and row styles (in place of a slow grouped `Form`) |
| `PrecisionSlider.swift` | Inspector slider: relative ⇧-fine drag, scrubbable/typeable value, double-click reset |
| `Thumbnails.swift` | `ThumbnailStore` (per window, background queue, negatives first), renderer (embedded RAW preview / small positive through the pipeline), disk cache |
| `AppModel+Grid.swift`, `RollGridView.swift` | Grid view state, thumbnail scheduling (live thumbnail of the open frame from its preview), G/E/arrow keys; grid tiles, shared badges and context menu |
| `Retag.swift`, `RetagView.swift` | Retag window: file-name parsing, camera codes, film names, rolls, writing, `NegConv Retag.json` |
| `MetadataRewriter.swift` | Lossless metadata replacement (`CGImageDestinationCopyImageSource`) + read-back verification |
| `HelpView.swift` | Help window (⌘?, user-facing copy of this README — keep in sync), About panel credits |
| `KeyMonitor.swift` | Loupe keys, zoom/pan gestures, tool keys, `\` before, J clipping, R / ⇧R reference |

## License
Copyright (C) 2026 TymancjO

NegConv is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version. See [`LICENSE`](LICENSE).

In short: use it, change it and share it freely, but if you distribute the app or a modified version, you must pass on the source code under the same license.

NegConv is distributed in the hope that it will be useful, but **WITHOUT ANY WARRANTY**; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. To the extent the law allows, the author is not liable for any damages arising from its use, including lost or damaged photos (sections 15–17 of the license).

The AgX tone curve is based on MIT-licensed work; see [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
