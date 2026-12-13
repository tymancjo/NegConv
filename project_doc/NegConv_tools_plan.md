# NegConv: dust finder, presets, export folder · plan

_2026-12-13 · Phases 1–2 released in v1.0 (build 15), plus coloured inspector headers and an inspector-scroll fix · Phase 3 not started_

## Goal
Four small workflow features, kept minimal (no catalog, no preset browser, no new panels):

1. **Dust finder**: suggest dust specks and fibres for review, on top of the spot tool.
2. **Development presets**: named, saved copies of "Copy Settings".
3. **Export presets**: named export settings, one click to switch.
4. **Export destination**: export asks where to go instead of always writing next to the NEFs.

## What already exists (from reading the code)
- **Manual spot healing is done.** `Spot` in the recipe (disc or brush stroke, source coordinates), Q tool: click, drag to paint, ⇧-click straight stroke, automatic clone source (`Analyzer.findCloneSource` / `findStrokeSource`), applied first in `Pipeline.spotted` on the linear decode. So item 1 is only the detection helper.
- Copy/paste: `clipboard: EditRecipe` (memory only) + `PasteOptions` + `pasted(_:into:)`. Presets reuse this.
- Export: `ExportSettings` (TIFF 16 / JPEG, quality, long edge) in UserDefaults; `export()` always writes `<roll>/NegConv Export/`. App is sandboxed with user-selected read/write.

## Phase 1 — Export destination + export presets (small, v1.0)
**Destination** (new `ExportSettings.destination`):
- *Ask once per roll* (new default): the first export after opening a roll shows a folder panel (can create folders), opening at the last used folder. Later exports of that roll go there without asking. The export status bar shows the folder with **Change…**.
- *Next to the RAW files*: today's behaviour (`NegConv Export` subfolder).
- Toggle **Subfolder per roll** (default on): writes into `<chosen>/<roll folder name>/`, so several rolls can share one export folder without mixing.
- Sandbox: the panel grants write access for the session, so **no bookmark and no entitlement change**. The last folder is stored only as a path hint for the panel.
- Same name = overwrite, as today (re-export updates the file).

**Export presets** (`ExportPreset { name, settings }`, a list in UserDefaults):
- Starters: "Master TIFF 16-bit" (full size) and "Web JPEG 2048 · 85". Editable and deletable.
- Export Settings sheet: preset picker at the top, **Save as Preset…**, **Delete**.
- File ▸ Export Preset ▸ (checkmarked list) to switch in one click. Picking a preset just copies its settings into `exportSettings`, so the export code is unchanged.
- The destination stays global, not per preset (keeps it simple; can be added later).

## Phase 2 — Development presets (small, v1.0)
- `DevPreset { name, options: PasteOptions, recipe: EditRecipe }`, one JSON file per preset in the app's Application Support `Presets/` folder (readable, easy to back up). `PasteOptions` becomes Codable.
- **Image ▸ Save Settings as Preset…**: name field + the same group toggles as the Paste sheet. Defaults: mode, inversion range/points, tone, WB, paper, levels, curves, mixer, presence, sharpening ON; crop, orientation, base area, layers, shooting data OFF. Spots are never included.
- **Image ▸ Apply Preset ▸ name** (current frame) and **Roll ▸ Apply Preset to Roll ▸ name**. Both call `pasted(preset.recipe, into:, options: preset.options)` (small refactor: options as a parameter).
- **Delete Preset ▸** submenu and **Show Presets Folder** (rename in Finder). No preset browser.
- Natural use: per film stock ("Ektar 100", "Portra 400 +⅓", "HP5 grade 3").

## Phase 3 — Dust finder (medium, v1.1, needs test scans)
**Physics.** A speck on the film blocks light, so in the base-divided scan it is a small, sharp **density peak**, roughly neutral (opaque in all channels), larger and much stronger than grain. It becomes a white speck in the positive.

**Detection** (one frame, on demand, in source coordinates like `Spot`):
1. Linear decode ÷ film base → density (log), luminance or per-channel; work at ½ resolution (≈ 10 µm/px on the D810, so 2 px catches 20 µm dust).
2. **Morphological top-hat** on density (CIMorphologyMinimum then Maximum = opening, subtract): keeps features narrower than the element (dust, fibres), removes edges and smooth tone. GPU, cheap.
3. Threshold at k × local grain noise (robust MAD per tile), so grainy films don't flood with hits. Sensitivity Low / Normal / High = k.
4. CPU: connected components; keep area 2–1500 px, require a strong peak. Optional cue for colour negatives: peak roughly equal in R, G, B. Inside the crop only (skip rebate and sprocket area). Cap ~200, strongest first.
5. Each hit → a disc (radius ≈ 1.5 × blob radius). Elongated hits (fibres, straight hairs) → a 2-point brush stroke along the main axis. Source from the existing `findCloneSource` / `findStrokeSource`.

**Review UI** (in the Spots section, spot tool active):
- **Find Dust** button + sensitivity. Hits show as dashed circles; click one to reject it (toggle). **Add N Spots** turns the rest into normal spots; **Discard** drops them. Candidates are not saved.
- Added spots carry `Spot.auto = true` (optional field, old sidecars decode) so **Remove Found Spots** can undo a whole pass. They can be moved or deleted like manual ones.

**Known limits** (no IR channel): bright details in the positive (glints, stars, street lights, catchlights) look like dust, hence review is required. Curved hairs need the brush. Positive (digital) frames are excluded; sensor dust there is a different, dark-and-soft problem.

**Later, only if Phase 3 works well:** "Find dust on all frames" in the background, reviewed per frame as you open them.

## Order and why
1 → 2 → 3. Phases 1 and 2 are a day or two each, independent, and fix daily friction (export folder first). Phase 3 needs tuning on real dusty scans: please put 3–4 frames aside (colour neg + B&W, one with a fibre).

## Not included
HEIC export, per-preset destinations, preset thumbnails or browser, auto-apply preset on import, sensor-dust removal for positive frames.
