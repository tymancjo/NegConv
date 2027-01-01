import AppKit
import SwiftUI

// MARK: - About

/// Standard macOS About panel (name, icon, version and build come from the bundle) with the
/// author, license and third-party credits. The full texts (LICENSE, THIRD_PARTY_NOTICES.md)
/// are also copied into the app's Resources.
enum AboutPanel {
    private static let repo = "https://github.com/tymancjo/NegConv"
    static let copyright = "Copyright © 2026 TymancjO"
    static let credits = """
        vibecoded by TymancjO

        Free software under the [GNU GPL, version 3 or later](\(repo)/blob/main/LICENSE). \
        You may use, change and share it under its terms. It comes with ABSOLUTELY NO WARRANTY.

        [Source code](\(repo))

        AgX tone curve based on the MIT-licensed implementation © 2024 Missing Deadlines \
        (Benjamin Wrensch), derived from AgX by Troy Sobotka. \
        [Third-party notices](\(repo)/blob/main/THIRD_PARTY_NOTICES.md)
        """

    @MainActor
    static func show() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let parsed = (try? AttributedString(markdown: credits, options: options)) ?? AttributedString(credits)
        let text = NSMutableAttributedString(parsed)
        text.addAttributes([
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: style
        ], range: NSRange(location: 0, length: text.length))
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: text,
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): copyright
        ])
        NSApp.activate()
    }
}

// MARK: - Help menu

/// Identity of the Help window. Plain enum (not on the View) so non-UI code can read it.
enum HelpWindow {
    static let id = "help"
    /// Also used by `AppModel.handle(_:)` to leave this window's keys and scrolls alone.
    static let title = "NegConv Help"
}

/// Help ▸ NegConv Help (⌘?). A View so it can read `openWindow` from the environment.
struct HelpMenuButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("NegConv Help") { openWindow(id: HelpWindow.id) }
            .keyboardShortcut("?", modifiers: .command)
    }
}

// MARK: - Help window

/// In-app copy of the user-facing part of README.md (workflow, keyboard, files).
/// Keep it in sync when the README changes.
struct HelpView: View {

    @State private var topic: HelpTopic? = .overview

    var body: some View {
        NavigationSplitView {
            List(HelpTopic.allCases, selection: $topic) { t in
                Label(t.title, systemImage: t.symbol).tag(t)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text((topic ?? .overview).title)
                        .font(.largeTitle.weight(.semibold))
                        .padding(.bottom, 4)
                    switch topic ?? .overview {
                    case .overview: HelpParagraphs(HelpContent.overview)
                    case .workflow: HelpSteps(HelpContent.workflow)
                    case .keyboard: HelpShortcutTable(HelpContent.shortcuts)
                    case .files: HelpParagraphs(HelpContent.files)
                    }
                }
                .padding(24)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
        }
        .frame(minWidth: 640, minHeight: 460)
    }
}

enum HelpTopic: String, CaseIterable, Identifiable, Hashable {
    case overview, workflow, keyboard, files
    var id: Self { self }
    var title: String {
        switch self {
        case .overview: "Overview"
        case .workflow: "Workflow"
        case .keyboard: "Keyboard"
        case .files: "Files"
        }
    }
    var symbol: String {
        switch self {
        case .overview: "info.circle"
        case .workflow: "list.number"
        case .keyboard: "keyboard"
        case .files: "doc.on.doc"
        }
    }
}

/// Inline Markdown (bold, italics, `code`) → styled text; falls back to plain text.
private func md(_ s: String) -> Text {
    let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    if let a = try? AttributedString(markdown: s, options: opts) { return Text(a) }
    return Text(s)
}

private struct HelpParagraphs: View {
    let items: [String]
    init(_ items: [String]) { self.items = items }

    var body: some View {
        ForEach(Array(items.enumerated()), id: \.offset) { _, p in
            if p.hasPrefix("## ") {
                Text(p.dropFirst(3)).font(.title3.weight(.semibold)).padding(.top, 6)
            } else if p.hasPrefix("- ") {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("•").foregroundStyle(.secondary)
                    md(String(p.dropFirst(2))).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                md(p).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct HelpSteps: View {
    let steps: [HelpStep]
    init(_ steps: [HelpStep]) { self.steps = steps }

    var body: some View {
        ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("\(i + 1)")
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.accentColor))
                VStack(alignment: .leading, spacing: 6) {
                    Text(step.title).font(.headline)
                    ForEach(Array(step.body.enumerated()), id: \.offset) { _, p in
                        md(p).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.vertical, 4)
            Divider()
        }
    }
}

private struct HelpShortcutTable: View {
    let rows: [(keys: String, action: String)]
    init(_ rows: [(keys: String, action: String)]) { self.rows = rows }

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 8) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                GridRow {
                    Text(r.keys)
                        .font(.body.monospaced().weight(.medium))
                        .gridColumnAlignment(.trailing)
                    md(r.action).fixedSize(horizontal: false, vertical: true)
                }
                Divider().gridCellUnsizedAxes(.horizontal)
            }
        }
    }
}

struct HelpStep {
    let title: String
    let body: [String]
}

// MARK: - Content (from README.md)

enum HelpContent {
    static let overview: [String] = [
        "NegConv converts camera-scanned colour negatives (Nikon NEF, Canon CR2/CR3, Fujifilm RAF) into positives. Developed on a Nikon D810 / D750.",
        "Everything is **non-destructive**: each frame's edits live in a JSON sidecar next to the RAW file, and roll-wide settings live in `NegConv Roll.json` in the roll folder. Nothing touches your RAW files.",
        "Each edit also remembers the version of Apple's RAW decoder it was made with, so a **macOS update** doesn't change finished photos. If this Mac normally uses another version, the inspector says so and offers **Use Current**. Photos edited before NegConv 1.11 get the version this Mac normally uses when you open their folder.",
        "## How the inspector is organised",
        "The inspector runs **top → bottom in processing order**: RAW decode → geometry → inversion (film base and density points) → roll → reference → exposure & white balance → layers → paper → levels → curves → colour mixer → presence → sharpening → film grain (digital photos) → spots → shooting data. Work through it in that order.",
        "## Sliders",
        "- Drag = relative; hold **⇧** for 10× finer control (any time, no jump).",
        "- Click the track to jump; **double-click** the slider or its title to reset.",
        "- Drag the number to scrub (⇧ fine), or click it to type (Return / Esc, ↑↓ step, ⇧↑↓ ×10).",
        "- Drag the inspector's left edge to widen the panel (300–560 pt) for longer sliders.",
        "## Checking your work",
        "- Hold `\\` for **before** — the plain inversion (crop, spots, base and points kept; everything after is reset).",
        "- Press **J** for the **clipping overlay**: red = will export as pure white, blue = pure black, magenta = both. Tested in the export colour space, so out-of-gamut colours show too.",
        "- Press **I** for the **photo info** in the corner: camera, focal length, exposure, date, file name, and whether the photo is picked, a panorama, part of one, or a version. On film it shows your Roll Info and Shooting Data, with the scan on a line of its own. A lens without electronics shows what is set in the camera (Nikon: Non-CPU lens data).",
        "- Tap **Z** (or ⌘1, or double-click) for 1:1; hold **Z** or **⌥** for a loupe at the cursor.",
        "## Import rolls from a card",
        "**File → Import Rolls from Card…** (⇧⌘I) copies the scan RAW files from a card into one folder per roll, named `<scan date>_<camera code>_<film>_<roll#>`, with frames `…_<roll#>_01.NEF`, `_02`, … in scan order. Nothing on the card is changed.",
        "- The whole card starts as one roll. Click a frame and press **N** to start a new roll there, **X** or Space to skip a frame (test, holder or overview shots); ←/→ move. The Rolls menu can propose splits where scanning paused.",
        "- Per roll: camera code (FEa, FEb, M645…) → make / model, film code → stock and box ISO, roll # (continues from the last import), scan date, and the Roll Info fields — written to the roll's `NegConv Roll.json`.",
        "- Every file is copied under a temporary name, read back and checked against the card by SHA-256 before it gets its final name; existing files and folders are never overwritten. Files already imported are recognised and skipped.",
        "- When done: Open Roll, Show in Finder, Eject Card.",
        "## Retag exported photos",
        "**File → Retag Exported Photos…** rewrites the metadata of JPEG / TIFF scans converted elsewhere (Capture One, Lightroom, older NegConv) so they describe the analog shot instead of the scanning camera.",
        "- Rolls come from file names `<date>_<camera code>_<film>_<roll#>_<frame#>` (date and camera code optional); camera code → make / model (remembered), film code → stock and box ISO, date from the name.",
        "- All old metadata (scan camera, lens, serial, XMP / IPTC copies, GPS, converter captions, embedded preview) is replaced by the same analog fields as an export. Image data is copied unchanged; each file is read back and gets ✓ only if nothing of the scanner is left.",
        "- Copies go to `Retagged/` unless you choose Replace originals. Edits are kept in `NegConv Retag.json`."
    ]

    static let workflow: [HelpStep] = [
        HelpStep(title: "Open the roll", body: [
            "**⌘O** opens the roll folder. Keep the RAW Decode settings (top of the inspector, collapsed) fixed for the whole roll.",
            "**G** shows the roll as a contact sheet in place of the preview; **E**, double-click or Return goes back to editing, arrows move between frames. Unedited frames show the camera's embedded negative, edited ones a small positive that follows your edits.",
            "**⌘I** Roll Info: camera, lens, film stock, box ISO / shot-at EI, development, date, location, credits. This — not the scan camera — goes into the exports."
        ]),
        HelpStep(title: "Geometry", body: [
            "Rotate (**⌘[ ⌘]**), flip (**⌘F**), straighten (**L**, draw along a horizon or vertical), crop (**C**, Return to apply).",
            "Crop inside the image, excluding the rebate and sprocket holes — the automatic points are measured inside the crop."
        ]),
        HelpStep(title: "Sample the film base", body: [
            "**W**, then drag a box on clear rebate (not on sprocket holes) on one frame.",
            "**Use for Whole Roll** — every frame without its own sample then uses it.",
            "Just one negative among other photos? Crop it and turn on **Single frame** in Inversion: it takes nothing from the roll and needs no base sample."
        ]),
        HelpStep(title: "Crop the rest and analyse the roll", body: [
            "Crop the other frames (paste the crop with **⇧⌘V** if the holder didn't move), then **Analyse Roll** in the Roll section (~2 s per frame). Exclude blank frames and test shots (**Exclude frame**, or right-click in the list).",
            "The roll points are the median of the frames' own points, so one or two badly exposed frames don't shift the roll. Frames whose density range is far off the roll's get a **Dense** (overexposed in camera) or **Thin** (underexposed) badge in the grid and the Roll section: they keep the roll colour but may want their own exposure or levels, and dense ones are worth re-scanning at +1.5 EV.",
            "**Points** — **Roll colour** (default): the colour balance of the roll's greys, fitted to each frame's range so no channel clips; neighbouring frames match and a sunset stays a sunset. **Neutral**: finds the greys in this frame and makes them neutral from shadows to highlights; with little grey it uses the roll's balance. **Frame**: each frame's own percentiles. **Roll**: identical points for the whole roll. Editing a density slider switches to manual.",
            "**Colour space** — new frames are inverted in **Rec. 2020**, which keeps strong reds calm. Frames edited in earlier versions stay on **sRGB (old)** and keep their look; switch them if you like. Exports don't change: JPEG is sRGB, TIFF is Adobe RGB."
        ]),
        HelpStep(title: "Exposure & white balance", body: [
            "**Smart Auto** (**⌘U**, digital photos only) is a starting point: it looks at the picture and sets Exposure, Highlights, Shadows and the master black and white levels, with Highlights and Shadows only as far as needed. White balance, colour, curves and layers stay as they are, dusk stays fairly dark, and **⌘Z** takes it back.",
            "**⇧W** and click something neutral, then set Exposure. **Contrast** makes the middle tones harder or softer around mid-grey, before the paper or base curve, so bright areas still roll off. **Clarity** does it locally: branches, ridges and clouds stand out, while the overall brightness stays. **Highlights / Shadows** darken or brighten only the bright / dark areas (up to ±1.5 EV). They work locally, on an edge-aware brightness map, so a sky gets darker while its clouds keep their detail, without halos around buildings. On digital photos, raised **Shadows** go much further: the deeper a shadow, the more it opens (up to about 5 EV), and noise and stray light are removed only where it is lifted. **Shadow lift ▸ Classic** is the old, gentler version, kept for photos edited before 1.6."
        ]),
        HelpStep(title: "Layers (local adjustments)", body: [
            "Burning and dodging under the enlarger — e.g. the graduated ND you didn't have on the camera. **+ Gradient**: drag ● (full effect) and ○ (fade end) on the image; ◆ or the dashed midline moves it. **+ Radial**: ◆ move, ● size & angle, ○ width, Feather; **Outside** for a vignette. **+ Full** covers the whole picture.",
            "**Brightness** and **Colour** narrow any of these masks, for example to the dark parts of a gradient, or only the blue sky. Turn one on, then set it with the eyedropper: click the photo, and fine-tune the range and its softness. Brightness runs from 0 (black) to 100 (white) as you see it after the general Exposure; an end at 0 or 100 is open. Both are measured before any layer, so changing a layer never moves its own mask.",
            "Per layer: Exposure, Contrast, Clarity, Highlights, Shadows, Temperature, Tint, Saturation, its own Curve (end points = black / white levels), Opacity. **M** shows the mask in red, ⌫ deletes the layer, Return leaves the tool. Applied in linear light before the paper curve, so a burned-in sky rolls off naturally. Masks stay on the film when you rotate or re-crop; paste them with the **Layers** option of ⇧⌘V."
        ]),
        HelpStep(title: "Paper (optional)", body: [
            "Turn on **Print on paper** for a print look. Grade (Soft / Normal / Hard) sets contrast around mid-grey; highlights roll off instead of clipping; Surface / Paper black sets how deep the blacks go (matte = lifted). Brightness stays on Exposure.",
            "Digital photos choose a base curve instead: **Standard**, **Slide** (steep middle, deep blacks, stronger colour, less range: expose for the lights or for the darks) or **AgX**."
        ]),
        HelpStep(title: "Levels & curves", body: [
            "Levels: per channel first, then RGB — trims on the print.",
            "Curves (RGB / R / G / B): click to add a point (it lands on the curve), drag to move (hold ⇧ for fine), drag a point off the graph to remove it (red ring) or use −. End points move like levels black / white. In / Out are shown 0–255, with the result's histogram behind the graph. View ▸ Histogram Above Inspector shows a larger one with clipping percentages."
        ]),
        HelpStep(title: "Colour mixer", body: [
            "**⌥⌘M** and click a colour (e.g. the sky), then shift its hue / saturation / luminance. Works in B&W too — it runs before Presence."
        ]),
        HelpStep(title: "Black & white (digital photos)", body: [
            "Turn on **Black & white** and pick a filter, as you would screw one in front of the lens: **Yellow**, **Orange** and **Red** darken a blue sky step by step, **Green** lightens leaves. **Strength** fades it. Red brings out more noise in the sky, and thin dark edges if the lens has colour fringes: turn on **Remove colour fringes** just below (the same switch as in Lens).",
            "**Brightness of colours** makes single colours lighter or darker. Or press the hand button (**⌥⌘M**) and drag up or down on the colour in the photo. Exposure, Contrast, Clarity, curves, layers and grain work as usual; the colour mixer and Presence are hidden until you switch back."
        ]),
        HelpStep(title: "Presence, sharpening, checking", body: [
            "**Vibrance** lifts muted colours (skin protected), **Saturation** scales all colour; both keep brightness (OkLab). Saturation −100 = B&W.",
            "**Sharpen** is a luminance-only unsharp mask on the finished tones. Amount 0–300 %, Radius in full-resolution pixels (≈ 0.6–1 for D810, 0.8–1.2 for D750), Threshold in levels (raise it if grain gets gritty). Judge it at 1:1 — the fitted preview only approximates it.",
            "**Remove colour fringes** (Lens section, digital photos and panoramas): takes away the red and blue lines some lenses draw along edges, stronger away from the lens centre. NegConv measures the lens in the photo itself, so it also works for old and shifted lenses. The first time takes a few seconds per RAW file, after that it costs nothing while editing. Purple glow around very bright light is something else and stays.",
            "**Film Grain** (digital photos only): generated grain with the size, strength and colour of Ektar 100. 100 % is the real strength; **35 mm** shows it larger than **645**. Judge it at 1:1.",
            "Hold `\\` for before, press **J** for the clipping overlay.",
            "**Match frames**: pin a finished frame as **reference** (**⇧R**). On the next frames show it side by side (**⌥⌘R**) or hold **R** to flash it in place, and use **Match WB to Reference** (**⇧⌥⌘W**) to copy its colour balance (neutral midtones; exposure untouched)."
        ]),
        HelpStep(title: "Dust & shooting data", body: [
            "**Q**, click specks; **drag to paint** along hairs and scratches; **⇧-click** draws a straight stroke from the last spot. Hold ⌥ for the 100 % loupe; space + drag pans at 1:1.",
            "Shooting Data (near the bottom): date & time, aperture, shutter (`1/125`, `2s`), lens, focal length, caption per frame — empty fields use the roll info."
        ]),
        HelpStep(title: "Copy to other frames", body: [
            "**⇧⌘C** copy settings → next frame **⇧⌘V** (choose what to paste, or Paste to All Frames).",
            "**⇧⌘S** saves the settings as a named **preset** (e.g. per film stock); **Edit → Apply Preset** (one frame or the whole roll). Presets are files in the Presets folder (Edit → Show Presets Folder): rename or delete them in Finder.",
            "**Reset Frame** (top of the inspector, **⇧⌘⌫**, or right-click a frame) clears every adjustment: crop, spots, layers and the frame's own base sample too. The Negative/Positive mode, shooting data and roll settings stay. **⌘Z** brings the edits back until you quit."
        ]),
        HelpStep(title: "Export", body: [
            "**⌘E** exports the frame, **⇧⌘E** the roll, **⌥⇧⌘E** only the picks (**P** flags a frame; **Picks Only** under the list hides the rest). The first export of a roll asks for a folder (a subfolder named after the roll is created inside) and later exports of that roll go there; **Change Folder…** picks another. Format, size, presets and destination: **⌥⌘E**; switch presets in the Export menu.",
            "If files with the same names are already there, NegConv asks once for the whole export: **Keep Both** saves the new ones under another name (`_BW` for black & white, otherwise `-2`, `-3`…), **Replace** overwrites the old ones."
        ]),
        HelpStep(title: "Versions of a photo", body: [
            "**⌘D** (or right-click → **New Version**) makes another version of a photo or panorama, for example one in colour and one in black and white. It starts with the current edits, appears right after the original as `… v2`, and has its own edits, pick and export (`… v2.jpg`).",
            "The RAW file is not duplicated: a version is a small file that needs its RAW file in the same folder. Right-click → **Move Version to Trash** removes one; the RAW file and the other versions stay."
        ]),
        HelpStep(title: "Clean up the roll", body: [
            "When you are done, **File → Clean Up Roll…** moves the frames you didn't pick out of the roll folder, together with their edit files: into a `_rejected` subfolder to check and delete in Finder, or to the Trash. The window shows what goes, what stays and how much space it frees; **P** rescues a frame. Unpicked panoramas and edited but unpicked frames come first.",
            "The RAW frames of a picked panorama stay without being picked (orange panorama icon). An unpicked panorama goes with its frames, except those you picked or another picked panorama uses. If one version of a photo stays, its RAW file and its other versions stay too. The command is off while nothing is picked."
        ]),
        HelpStep(title: "Digital photos (Positive mode)", body: [
            "For ordinary digital RAWs: pick **Positive** at the top of the inspector, or **Roll ▸ Set Whole Roll to Positive**. No film base, no inversion.",
            "New and unedited photos use the **Rec. 2020** colour space (Base Curve section): Highlights at −100 brings everything the sensor recorded back below white, at any exposure, and colours are fitted softly into the export's colour space. Photos edited before 1.5 stay on **sRGB (old)** and keep their look; switch them there, or **Use for Whole Roll**.",
            "**RAW White Balance**: as shot from the camera, adjustable in Kelvin / tint (presets, **As Shot**). **Base Curve** (the Paper section) gives the default look — tweak or Reset. Everything else works as for negatives; exports keep the camera's EXIF."
        ]),
        HelpStep(title: "Panoramas (shift lens or hand-turned)", body: [
            "Select one of the frames, then **⇧⌘P** (or right-click → **New Panorama…**). Frames shot within 15 s of each other are ticked already; change the ticks if needed and press **Create Panorama**. 2 to 9 overlapping frames from one camera, in a row, a column or a grid.",
            "The panorama appears in the list as one photo (marked with a small panorama icon). It is stitched from the RAW data before any edit, so white balance, highlights, shadows and noise reduction have the same range as on a single RAW. All frames share one white balance, and small exposure differences are evened out.",
            "It starts with the look of its middle frame and a crop without empty corners. The RAW files are not changed and have to stay in the folder: the panorama is only a small `.negpano` file next to them. Right-click → **Move Panorama to Trash** removes it. Wide turns of the camera need a projection NegConv doesn't have; shifts and small turns are fine."
        ])
    ]

    static let shortcuts: [(keys: String, action: String)] = [
        ("⌘O", "Open roll folder"),
        ("G  E", "Grid (contact sheet) / loupe — in the grid: arrows move, Return or double-click edits"),
        ("⌘[  ⌘]", "Rotate left / right"),
        ("⌘F", "Flip horizontal"),
        ("C, Return", "Crop, apply crop"),
        ("L", "Straighten (draw line)"),
        ("W", "Sample film base"),
        ("⌘\\", "Show negative / positive"),
        ("hold \\", "Before (plain inversion)"),
        ("J", "Clipping overlay on/off (red highlights, blue shadows, magenta both)"),
        ("⇧R", "Pin current frame as reference"),
        ("hold R", "Flash the reference in place of this frame"),
        ("⌥⌘R", "Reference side by side"),
        ("⇧⌥⌘W", "Match white balance to reference"),
        ("⇧W", "White-balance picker"),
        ("⌥⌘M", "Colour-mixer picker"),
        ("M", "Layers: show / hide the mask · ⌫ delete layer · Return done"),
        ("Q", "Spot removal — click = spot, drag = brush stroke, ⇧-click = straight stroke, `[` `]` size, ⌫ delete, Return done"),
        ("Space + drag", "Pan the 1:1 view (any tool; in the spot tool plain drag paints)"),
        ("hold Z or ⌥", "Loupe at cursor (⌥ + scroll/pinch or +/− for 100 / 200 / 400 %)"),
        ("Z, ⌘1, dbl-click", "1:1 view (drag/scroll to pan, pinch or +/− to zoom, Esc to fit)"),
        ("+  −, pinch", "Zoom: 50 / 70 / 85 % of fit, fit, then 100 / 200 / 400 %. Below fit, swatches set the background (also View → Background)"),
        ("I", "Photo info on the picture: camera, focal length, exposure, date, marks (not in exports)"),
        ("P", "Pick / unpick the frame (list, grid and editor)"),
        ("⇧⌘C  ⇧⌘V", "Copy / paste settings"),
        ("⇧⌘S", "Save settings as preset"),
        ("⇧⌘⌫", "Reset frame: clear all adjustments (⌘Z undoes it)"),
        ("⌘E  ⇧⌘E  ⌥⇧⌘E", "Export frame / roll / picks"),
        ("⌥⌘E", "Export settings"),
        ("⌘D", "New version of the photo"),
        ("⇧⌘P", "New panorama from overlapping frames"),
        ("⌘I", "Roll Info (shooting data for the whole roll)"),
        ("⇧⌘I", "Import rolls from a card"),
        ("Esc", "Exit current tool"),
        ("⌘?", "This help")
    ]

    static let files: [String] = [
        "## Next to each RAW file",
        "`<name>.NEF.negconv.json` (or `.CR3`, `.RAF`, …) — the frame's recipe (incl. per-frame shooting data) plus the roll decode settings. Autosaved.",
        "## In the roll folder",
        "`NegConv Roll.json` — roll decode settings (authoritative), roll film base (frame, area, RGB), excluded frames, picks, reference frame, roll info (shooting data) and the roll analysis (roll density points, each frame's own points + per-frame fingerprints for the “out of date” check).",
        "`_rejected/` — frames moved out by Clean Up Roll, each with its edit file (`_rejected 2` if the names are already there). To bring one back, move both files up into the roll folder and open the roll again.",
        "`NegConv Import.json` — written by Import Rolls: which card file became which frame (original name, capture time, size, SHA-256); used to recognise files already imported.",
        "## In a folder of retagged exports",
        "`NegConv Retag.json` — roll info and per-frame overrides of the Retag window.",
        "## Exports",
        "`<chosen folder>/<roll>/<name>.tif | .jpg` (or `NegConv Export/` next to the RAWs, if set)",
        "- **TIFF**: 16-bit RGB, Adobe RGB (1998), uncompressed.",
        "- **JPEG**: 8-bit sRGB.",
        "Both carry the analog shooting data: Make / Model / Lens / ISO (EI) / f / shutter / date taken, description + IPTC caption (caption — film — development — notes), IPTC keywords (film stock + yours), location, artist, copyright, local time-zone offsets. The scan itself appears only as Software, DateTimeDigitized and `Scan of <NEF>` in the user comment."
    ]
}
