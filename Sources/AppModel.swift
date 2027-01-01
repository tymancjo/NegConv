import AppKit
import CoreImage
import Observation
import SwiftUI

enum EditTool: Equatable {
    case none, crop, sampleBase, whiteBalance, straighten, spot, colorPick, mask

    /// Tools that work on the uncropped negative (need to see the rebate / full frame).
    var showsNegative: Bool { self == .crop || self == .sampleBase }
}

@MainActor
@Observable
final class AppModel {
    /// Long edge of the preview decode. 2560 px ≈ scale 0.35 on a D810/D750 frame.
    static let previewLongEdge: CGFloat = 2560

    // MARK: - Grid view & thumbnails

    enum ViewMode: Hashable { case loupe, grid }
    /// Lightroom-style: G = grid (contact sheet) in place of the preview, E = back to the loupe.
    var viewMode: ViewMode = .loupe {
        didSet { if viewMode == .grid { tool = .none } }
    }
    /// Thumbnails of the roll (sidebar + grid).
    let thumbnails = ThumbnailStore()
    /// Columns of the grid as laid out (for ↑/↓ navigation).
    @ObservationIgnored var gridColumns = 1
    @ObservationIgnored var thumbnailTask: Task<Void, Never>?
    @ObservationIgnored var thumbnailDirty = Set<URL>()

    private(set) var folderURL: URL?
    private(set) var files: [URL] = []

    var selection: URL? {
        didSet {
            guard oldValue != selection else { return }
            open.update(from: recipe)
            scheduleDecode(debounce: false)
        }
    }

    /// Roll-level decode settings: identical for every frame of the roll.
    var rollDecode = DecodeSettings() {
        didSet {
            guard oldValue != rollDecode else { return }
            scheduleDecode(debounce: true)
            // Every sidecar records the decode settings: re-save all edited frames.
            markDirty(Set(recipes.keys))
            saveRoll()
            scheduleRollBaseRemeasure()
            scheduleThumbnails(Set(files))
        }
    }

    // MARK: - Roll (shared base, roll analysis) — `NegConv Roll.json`

    /// Film base shared by the roll; frames without their own sample use it.
    private(set) var rollBase: RollBase? { didSet { if oldValue != rollBase { saveRoll(); scheduleThumbnails(Set(files)) } } }
    /// Frames (file names) left out of the roll analysis.
    private(set) var rollExcluded: Set<String> = [] { didSet { if oldValue != rollExcluded { saveRoll() } } }
    /// Frames (file names) flagged as picks (P). In the roll file, not the recipe: a pick is not an
    /// edit, so it isn't copied, pasted, reset or undone with one.
    private(set) var rollPicked: Set<String> = [] { didSet { if oldValue != rollPicked { saveRoll() } } }
    /// Panoramas of the roll with the names of their RAW frames (none if the file can't be read).
    private(set) var panoramaFrames: [URL: [String]] = [:] {
        didSet {
            var users: [String: [URL]] = [:]
            for (pano, names) in panoramaFrames { for n in names { users[n, default: []].append(pano) } }
            panoramasByFrame = users
        }
    }
    /// The same the other way round: RAW file name → panoramas made from it.
    private(set) var panoramasByFrame: [String: [URL]] = [:]
    /// Every version (see `FrameVersion`) with the name of the photo it is a version of.
    private(set) var originals: [URL: String] = [:]
    /// Show only the picks in the list and the grid.
    var picksOnly = false
    private(set) var rollAnalysis: RollAnalysis? { didSet { if oldValue != rollAnalysis { saveRoll(); scheduleThumbnails(Set(files)) } } }

    /// How much usable grey each frame had when last measured with Neutral points, 0…1.
    private(set) var neutralTrust: [URL: Float] = [:]

    private(set) var isAnalysing = false
    private(set) var analysisProgress: Double = 0

    @ObservationIgnored private var analysisTask: Task<Void, Never>?
    @ObservationIgnored private var rollBaseTask: Task<Void, Never>?
    /// Per-frame density histograms of the last analysis, keyed by file name (memory only).
    @ObservationIgnored private var histogramCache: [String: (fingerprint: String, m: FrameMeasurement)] = [:]

    /// Per-frame edits. Autosaved (debounced) to `<name>.<ext>.negconv.json` next to each RAW file.
    private(set) var recipes: [URL: EditRecipe] = [:] {
        didSet {
            var changed = Set<URL>()
            for (k, v) in recipes where oldValue[k] != v { changed.insert(k) }
            updateSummaries(changed, old: oldValue)
            markDirty(changed)
            scheduleThumbnails(changed)
            // Positive frames carry their own RAW white balance: re-decode when it changes.
            if let sel = selection, changed.contains(sel),
               rollDecode.forFrame(oldValue[sel] ?? EditRecipe()) != rollDecode.forFrame(recipes[sel] ?? EditRecipe()) {
                scheduleDecode(debounce: true)
            }
            if let sel = selection, changed.contains(sel) { ensureCleanShadows() }
        }
    }

    // MARK: - What the interface follows
    //
    // Views that read `recipes` or `recipe` are redrawn on every slider step. Everything but the
    // photo itself reads these instead, which change only when the answer does.

    /// The open frame's recipe in parts (menus, toolbar, inspector).
    var open: OpenRecipe { openRecipe }
    @ObservationIgnored private lazy var openRecipe = OpenRecipe(model: self)
    /// Frames with the "edited" mark.
    private(set) var editedFrames: Set<URL> = []
    /// Goes up when some frame's `RollTraits` change. Lists over the whole roll follow this and read
    /// the recipes through `_recipes`, which isn't tracked.
    private var rollRevision = 0

    /// The parts of a recipe that decide what can be exported or analysed.
    private struct RollTraits: Equatable {
        let geometry: Geometry, baseRect: CGRect?, standalone: Bool, source: SourceKind, toneSpace: InversionSpace
        init(_ r: EditRecipe) {
            geometry = r.geometry
            baseRect = r.inversion.baseRect
            standalone = r.inversion.standalone
            source = r.source
            toneSpace = r.toneSpace
        }
    }

    private func updateSummaries(_ changed: Set<URL>, old: [URL: EditRecipe]) {
        if let sel = selection, changed.contains(sel) || recipes[sel] == nil { open.update(from: recipe) }
        let removed = old.keys.filter { recipes[$0] == nil }
        var edited = editedFrames.subtracting(removed)
        for url in changed {
            if let r = recipes[url], r.countsAsEdited { edited.insert(url) } else { edited.remove(url) }
        }
        if edited != editedFrames { editedFrames = edited }
        if !removed.isEmpty || changed.contains(where: { old[$0].map(RollTraits.init) != recipes[$0].map(RollTraits.init) }) {
            rollRevision += 1
        }
    }

    // MARK: - Sidecar autosave

    @ObservationIgnored private var dirty = Set<URL>()
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var suppressSave = false
    @ObservationIgnored private var terminateObserver: Any?

    init() {
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushSaves() }
        }
    }

    private func markDirty(_ urls: Set<URL>) {
        guard !suppressSave, !urls.isEmpty else { return }
        dirty.formUnion(urls)
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            flushSaves()
        }
    }

    func flushSaves() {
        saveTask?.cancel()
        if rollSaveTask != nil { rollSaveTask?.cancel(); rollSaveTask = nil; saveRoll() }
        let urls = dirty
        dirty = []
        // Look the decoder versions up together, not one after the other while saving.
        RawVersions.prepare(urls.filter { u in recipes[u].map { $0.usesOwnDecode && $0.rawVersion == nil } == true }
            .map(Panorama.metadataSource))
        for url in urls {
            guard let r = recipes[url] else { continue }
            do {
                try Sidecar.save(sidecarFile(r, for: url), for: url)
            } catch {
                errorMessage = "Couldn't save settings for \(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Export

    var exportSettings = ExportSettings.load() {
        didSet { if oldValue != exportSettings { exportSettings.save() } }
    }
    var isExportSettingsShown = false
    var isPanoramaSheetShown = false
    var isCleanUpSheetShown = false
    /// Clean Up Roll sheet: files are being moved, the tile P acts on, and the tiles in order.
    var isCleaningUp = false
    var cleanUpSelection: URL?
    @ObservationIgnored var cleanUpOrder: [URL] = []

    private(set) var isExporting = false
    private(set) var exportStatus: String?
    private(set) var exportProgress: Double = 0
    private(set) var lastExportFolder: URL?
    /// Export folder chosen for the open roll (`askPerRoll`); cleared when another roll opens.
    private(set) var rollExportFolder: URL?
    /// Last folder picked in the export panel (only a starting point for the next panel).
    private static let lastExportBaseKey = "NegConv.lastExportBase"

    // MARK: Export presets

    var exportPresets = ExportPreset.loadAll() {
        didSet { if oldValue != exportPresets { ExportPreset.saveAll(exportPresets) } }
    }

    /// The preset matching the current format/quality/size, if any.
    var currentExportPreset: ExportPreset? {
        exportPresets.first { $0.output == exportSettings.output }
    }

    func applyExportPreset(_ p: ExportPreset) { exportSettings.output = p.output }

    func saveExportPreset(named name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        exportPresets.removeAll { $0.name == n }
        exportPresets.append(ExportPreset(name: n, output: exportSettings.output))
    }

    func deleteExportPreset(_ p: ExportPreset) { exportPresets.removeAll { $0.id == p.id } }

    // MARK: Export destination

    /// Folder panel for the open roll's exports. Returns nil if cancelled.
    private func askExportFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Export Here"
        let roll = folderURL?.lastPathComponent ?? "this roll"
        panel.message = exportSettings.subfolderPerRoll
            ? "Choose where to export \(roll). A subfolder “\(roll)” is created inside."
            : "Choose where to export \(roll)."
        if let path = UserDefaults.standard.string(forKey: Self.lastExportBaseKey) {
            panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        UserDefaults.standard.set(url.path, forKey: Self.lastExportBaseKey)
        rollExportFolder = url
        return url
    }

    /// Pick a different export folder for the open roll.
    func changeExportFolder() {
        guard folderURL != nil, !isExporting else { return }
        _ = askExportFolder()
    }

    /// Output folder for this export, asking if needed. nil = cancelled.
    private func exportDirectory(rollFolder folder: URL) -> URL? {
        switch exportSettings.destination {
        case .nextToRaws:
            return folder.appendingPathComponent("NegConv Export", isDirectory: true)
        case .askPerRoll:
            guard let base = rollExportFolder ?? askExportFolder() else { return nil }
            return exportSettings.subfolderPerRoll
                ? base.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
                : base
        }
    }

    /// Frames that can be exported: edited, with a base of their own or a roll base.
    var exportableCount: Int { files.filter(canExport).count }

    private func canExport(_ url: URL) -> Bool {
        _ = rollRevision
        guard let r = _recipes[url] else { return false }
        return hasBase(r)
    }

    func exportCurrentFrame() {
        guard let s = selection else { return }
        export([s])
    }

    func exportRoll() { export(files) }

    /// Picked frames, in roll order.
    var pickedFiles: [URL] { files.filter(isPicked) }
    var exportablePickCount: Int { pickedFiles.filter(canExport).count }

    func exportPicks() { export(pickedFiles) }

    func dismissExportStatus() { exportStatus = nil }

    func revealExports() {
        guard let f = lastExportFolder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([f])
    }

    private func export(_ urls: [URL]) {
        guard let folder = folderURL, !isExporting else { return }
        flushSaves()
        guard let outDir = exportDirectory(rollFolder: folder) else { return }
        do {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        } catch {
            exportStatus = "Can't create \(outDir.lastPathComponent): \(error.localizedDescription)"
            return
        }

        let frames: [(url: URL, recipe: EditRecipe)] = urls.compactMap { u in
            guard canExport(u), let r = recipes[u] else { return nil }
            return (u, r)
        }
        let skipped = urls.count - frames.count
        guard !frames.isEmpty else {
            exportStatus = "Nothing to export — sample the film base first."
            return
        }

        // One question for the whole export, before anything is rendered.
        let naming = ExportNaming(
            frames: frames.map {
                .init(stem: $0.url.deletingPathExtension().lastPathComponent,
                      isBlackWhite: $0.recipe.isBlackWhite)
            },
            fileExtension: exportSettings.format.fileExtension,
            rollStems: files.map { $0.deletingPathExtension().lastPathComponent },
            exists: { FileManager.default.fileExists(atPath: outDir.appendingPathComponent($0).path) })
        guard let names = naming.resolve(folderName: outDir.lastPathComponent) else { return }

        let jobs: [Exporter.Job] = zip(frames, names).map { frame, name in
            let (u, r) = frame
            return Exporter.Job(source: u, recipe: r, decode: rollDecode.forFrame(r),
                                rollBase: rollBaseRGB(for: r),
                                rollAnalysis: rollAnalysis(for: r),
                                destination: outDir.appendingPathComponent(name),
                                settings: exportSettings,
                                rollMeta: rollMeta,
                                frameIndex: files.firstIndex(of: u) ?? 0)
        }

        isExporting = true
        exportProgress = 0
        lastExportFolder = outDir
        exportStatus = "Exporting 1 of \(jobs.count)…"

        // Orchestrate on the main actor (UI state); each heavy export runs in a detached task.
        Task { @MainActor in
            var failures: [String] = []
            let start = Date()
            for (i, job) in jobs.enumerated() {
                exportStatus = "Exporting \(i + 1) of \(jobs.count) — \(job.source.deletingPathExtension().lastPathComponent)"
                exportProgress = Double(i) / Double(jobs.count)
                let error: String? = await Task.detached(priority: .userInitiated) {
                    do {
                        try autoreleasepool { try Exporter.export(job) }
                        return nil
                    } catch {
                        return error.localizedDescription
                    }
                }.value
                if let error { failures.append(error) }
            }
            let secs = Date().timeIntervalSince(start)
            isExporting = false
            exportProgress = 1
            var msg = "Exported \(jobs.count - failures.count) × \(jobs.first?.settings.summary ?? "") to \(outDir.lastPathComponent) in \(String(format: "%.0f", secs)) s"
            if skipped > 0 { msg += " · skipped \(skipped) without film base" }
            if !failures.isEmpty { msg += " · failed: " + failures.joined(separator: "; ") }
            exportStatus = msg
        }
    }

    /// The recipe of the selected frame.
    var recipe: EditRecipe {
        get { selection.flatMap { recipes[$0] } ?? EditRecipe() }
        set {
            guard let selection else { return }
            recipes[selection] = newValue
        }
    }

    /// Panoramas have no Apple version to compare with.
    var showsAppleDefault: Bool { compareAppleDefault && selection.map(Panorama.isPanorama) != true }
    var compareAppleDefault = false {
        didSet { if oldValue != compareAppleDefault { scheduleDecode(debounce: false) } }
    }

    /// Active interactive tool. Leaving the crop tool re-measures the auto black/white points,
    /// because they must be computed on the cropped area only.
    var tool: EditTool = .none {
        didSet {
            if oldValue == .crop && tool != .crop { refreshInversion() }
            if tool != .mask { maskPick = nil }
        }
    }

    /// Bypass the inversion and show the linear negative.
    var showNegative = false

    /// Held `\`: show "before" — the plain inversion (see `EditRecipe.before`).
    private(set) var showBefore = false
    /// Output clipping overlay (J): red highlights, blue shadows, in the export's colour space.
    var showClipping = false
    /// Local adjustment layers: the one being edited, and the red mask view (M).
    var selectedLayerID: UUID? {
        didSet { if oldValue != selectedLayerID { maskPick = nil } }
    }
    var showMask = false
    /// Layer tool: the next click on the photo sets this range of the selected layer's mask.
    var maskPick: MaskPick?

    /// Recipe the positive is rendered with: the real one, or "before" while `\` is held.
    private var displayRecipe: EditRecipe { showBefore ? recipe.before : recipe }

    private(set) var preview: DecodedRaw?
    private(set) var isDecoding = false
    private(set) var errorMessage: String?
    /// True while `neutraliseBase()` is solving the decode white balance.
    private(set) var isNeutralising = false

    @ObservationIgnored private let decoder = RawDecoder()
    @ObservationIgnored private var decodeTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    // MARK: - Derived images

    /// Decoded preview of the selected frame, if it has arrived.
    private var currentDecode: DecodedRaw? {
        guard let preview, preview.url == selection else { return nil }
        return preview
    }

    var hasPreview: Bool { currentDecode != nil }

    /// Oriented (rotated + flipped), uncropped negative.
    var orientedImage: CIImage? {
        currentDecode.map { Pipeline.oriented($0.image, recipe.geometry) }
    }

    /// What the preview shows. Tools show the whole uncropped negative so the rebate is visible.
    var displayImage: CIImage? { shownImage(clip: showClipping) }

    /// `clip: false` for measurements (histogram) — the overlay is only paint.
    private func shownImage(clip: Bool) -> CIImage? {
        // Hold R: the reference frame in place of the current one.
        if showReferenceFlash, let ref = referenceImage,
           tool == .none || tool == .spot || tool == .whiteBalance || tool == .colorPick {
            return clip ? Pipeline.clipWarning(ref, format: exportSettings.format) : ref
        }
        guard let decode = currentDecode else { return nil }
        let g = recipe.geometry
        switch tool {
        case .sampleBase:
            // Unstraightened: the base rect maps 1:1 to source coordinates.
            return Pipeline.oriented(decode.image, g)
        case .crop:
            return Pipeline.straightened(Pipeline.oriented(Pipeline.spotted(decode.image, recipe.spots), g), g)
        case .straighten:
            // Whole frame, as a positive if possible, so horizons/verticals are easy to see.
            let full = Pipeline.straightened(Pipeline.oriented(Pipeline.spotted(decode.image, recipe.spots), g), g)
            guard recipe.isRenderable, !showNegative else { return full }
            let clean = decode.clean.map {
                Pipeline.straightened(Pipeline.oriented(Pipeline.spotted($0, recipe.spots), g), g)
            }
            return Pipeline.positive(full, displayRecipe, detailScale: CGFloat(decode.scale), clean: clean,
                                     grainSeed: Grain.seed(for: decode.url),
                                     output: exportSettings.format)
        case .none, .whiteBalance, .spot, .colorPick, .mask:
            return processed(decode, scale: CGFloat(decode.scale), clip: clip)
        }
    }

    /// Geometry + inversion + tone (unless showing the negative). Resolution-independent, so it
    /// is used for the preview and for the full-res loupe alike. `scale` = decode scale of
    /// `linear` (1 = full resolution), so the sharpening radius matches the export.
    private func processed(_ decode: DecodedRaw, scale: CGFloat, clip: Bool) -> CIImage {
        let linear = decode.image
        let cropped = Pipeline.framed(linear, recipe)
        if showNegative || showsAppleDefault || !recipe.isRenderable { return cropped }
        var positive = Pipeline.positive(cropped, displayRecipe, detailScale: scale,
                                         sourceSize: linear.extent.size,
                                         clean: decode.clean.map { Pipeline.framed($0, recipe) },
                                         grainSeed: Grain.seed(for: decode.url),
                                         output: exportSettings.format)
        if showMask, tool == .mask, let layer = selectedLayer {
            let space = LayerSpace(geometry: recipe.geometry, sourceSize: linear.extent.size)
            positive = Pipeline.maskOverlay(positive, layer: layer, space: space,
                                            source: layer.mask.hasRanges
                                                ? Pipeline.maskSource(cropped, recipe, space)
                                                : nil)
        }
        return clip ? Pipeline.clipWarning(positive, format: exportSettings.format) : positive
    }

    // MARK: - Tone

    /// Set white balance so the clicked point (normalised in the displayed, cropped image)
    /// becomes neutral. Sampled after inversion, before the current tone, so it is absolute.
    func pickWhiteBalance(at p: CGPoint) {
        guard let decode = currentDecode, recipe.isRenderable else { return }
        let cropped = Pipeline.framed(decode.image, recipe)
        let positive = Pipeline.inverted(cropped, recipe)
        guard let sample = Analyzer.average(positive, around: p),
              let wb = Tone.whiteBalance(neutralizing: sample) else {
            errorMessage = "That spot is too dark or clipped for a white-balance sample."
            return
        }
        recipe.tone.temperature = wb.temperature
        recipe.tone.tint = wb.tint
        tool = .none
    }

    /// Set the brightness or colour range of the selected layer's mask from a click (normalised in
    /// the displayed, cropped image), measured on the same smoothed picture as the mask itself.
    func pickMaskRange(_ pick: MaskPick, at p: CGPoint) {
        guard let decode = currentDecode, recipe.isRenderable, let i = selectedLayerIndex else { return }
        let space = LayerSpace(geometry: recipe.geometry, sourceSize: decode.image.extent.size)
        guard let source = Pipeline.maskSource(Pipeline.framed(decode.image, recipe), recipe, space),
              let v = Analyzer.average(source, around: p, radiusFraction: 0.003) else {
            errorMessage = "That spot can't be measured."
            return
        }
        let sample = MaskSample(v)
        switch pick {
        case .brightness:
            recipe.layers[i].mask.brightness.centre(on: sample.brightness)
        case .colour:
            guard sample.saturation > ColourRange.neutral.upperBound else {
                errorMessage = "That spot is almost neutral. Pick a more colourful area."
                return
            }
            recipe.layers[i].mask.colour.enabled = true
            recipe.layers[i].mask.colour.hue = sample.hue
        }
        errorMessage = nil
        maskPick = nil
    }

    func resetTone() { recipe.tone = Tone() }

    /// Exposure and white balance only; levels are untouched.
    func resetExposureWB() {
        recipe.tone.exposureEV = 0
        recipe.tone.temperature = 0
        recipe.tone.tint = 0
    }

    // MARK: - Colour mixer

    var selectedColorBand: ColorMix.Band = .blue
    private(set) var lastPickedHue: Double?

    /// Click a colour in the image → select the band it belongs to. Sampled after tone, before
    /// the mixer (and before presence), so it reflects the colour as the mixer sees it — this
    /// also works when the image is shown in B&W.
    func pickColorBand(at p: CGPoint) {
        guard let decode = currentDecode, recipe.isRenderable else { return }
        let linear = Pipeline.inverted(Pipeline.framed(decode.image, recipe), recipe)
        let clean = recipe.liftsShadows ? decode.clean.map { Pipeline.framed($0, recipe) } ?? linear : nil
        let positive = Pipeline.curved(
            Pipeline.toned(linear, recipe.tone, recipe.paper, wide: recipe.isWide, clean: clean),
            recipe.curves)
        guard let lin = Analyzer.average(positive, around: p) else { return }
        // γ-encode like the kernel, then HSV.
        let r = Double(powf(max(lin.x, 0), 1 / 2.2)), g = Double(powf(max(lin.y, 0), 1 / 2.2)),
            b = Double(powf(max(lin.z, 0), 1 / 2.2))
        let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn
        guard mx > 0, d / mx > 0.06 else {
            errorMessage = "That spot is almost neutral — pick a more colourful area."
            return
        }
        var h: Double
        if mx == r { h = 60 * ((g - b) / d).truncatingRemainder(dividingBy: 6) }
        else if mx == g { h = 60 * ((b - r) / d + 2) }
        else { h = 60 * ((r - g) / d + 4) }
        if h < 0 { h += 360 }
        lastPickedHue = h
        selectedColorBand = ColorMix.Band.nearest(to: h)
        errorMessage = nil
        tool = .none
    }

    /// Start of a drag on the photo: the colour bands under the pointer and their shares, the larger
    /// one scaled to 1. nil (with a message) where the photo has no clear colour.
    func blackWhiteBands(at p: CGPoint) -> [(band: Int, share: Float)]? {
        guard let decode = currentDecode, recipe.isRenderable else { return nil }
        let space = LayerSpace(geometry: recipe.geometry, sourceSize: decode.image.extent.size)
        guard let source = Pipeline.maskSource(Pipeline.framed(decode.image, recipe), recipe, space),
              let v = Analyzer.average(source, around: p, radiusFraction: 0.003) else { return nil }
        let sample = MaskSample(v)
        guard sample.saturation > 0.025 else {
            errorMessage = "That spot is almost neutral. Pick a more colourful area."
            return nil
        }
        errorMessage = nil
        let bands = BlackWhite.bands(at: sample.hue)
        let top: Float = max(bands[0].share, bands[1].share)
        var out: [(band: Int, share: Float)] = []
        for b in bands where b.share > 0.05 * top { out.append((band: b.band, share: b.share / top)) }
        return out
    }

    // MARK: - View ↔ framed-image mapping (fit view and 1:1 view)

    private var backingScale: CGFloat { NSScreen.main?.backingScaleFactor ?? 2 }

    /// View point (SwiftUI points, y-down) → normalised point in the framed image (y-up).
    func framedNormalized(fromView p: CGPoint, viewSize: CGSize) -> CGPoint? {
        if actualSize, let src = detailSource {
            let size = src.image.extent.size
            let z = loupeZoom / src.scale
            return CGPoint(x: actualCenter.x + (p.x - viewSize.width / 2) * backingScale / z / size.width,
                           y: actualCenter.y - (p.y - viewSize.height / 2) * backingScale / z / size.height)
        }
        guard let img = displayImage else { return nil }
        let fit = FitLayout.fitRect(content: img.extent.size, in: viewSize, zoom: fitZoom)
        return CGPoint(x: (p.x - fit.minX) / fit.width, y: 1 - (p.y - fit.minY) / fit.height)
    }

    /// Normalised framed point → view point.
    func viewPoint(fromFramed n: CGPoint, viewSize: CGSize) -> CGPoint? {
        if actualSize, let src = detailSource {
            let size = src.image.extent.size
            let z = loupeZoom / src.scale
            return CGPoint(x: viewSize.width / 2 + (n.x - actualCenter.x) * size.width * z / backingScale,
                           y: viewSize.height / 2 - (n.y - actualCenter.y) * size.height * z / backingScale)
        }
        guard let img = displayImage else { return nil }
        let fit = FitLayout.fitRect(content: img.extent.size, in: viewSize, zoom: fitZoom)
        return CGPoint(x: fit.minX + n.x * fit.width, y: fit.minY + (1 - n.y) * fit.height)
    }

    /// View points per source pixel of the preview decode (for drawing spot radii).
    func viewPointsPerSourcePreviewPixel(viewSize: CGSize) -> CGFloat? {
        guard let decode = currentDecode, let img = displayImage, img.extent.width > 0 else { return nil }
        // Framed preview pixels and source preview pixels have the same scale.
        if actualSize, let src = detailSource {
            let z = loupeZoom / src.scale            // device px per detail-image px
            let detailPerPreview = src.image.extent.width / img.extent.width
            return z * detailPerPreview / backingScale
        }
        _ = decode
        let fit = FitLayout.fitRect(content: img.extent.size, in: viewSize, zoom: fitZoom)
        return fit.width / img.extent.width
    }

    // MARK: - Spots

    /// Brush radius as a fraction of the source long edge (0.004 ≈ 29 px on a D810 frame).
    var brushRadius: CGFloat = 0.004
    private(set) var selectedSpotID: UUID?

    var sourceLongEdgePreview: CGFloat? {
        currentDecode.map { max($0.image.extent.width, $0.image.extent.height) }
    }

    func resizeBrush(_ factor: CGFloat) {
        brushRadius = min(max(brushRadius * factor, 0.0008), 0.05)
        if let id = selectedSpotID, let i = recipe.spots.firstIndex(where: { $0.id == id }) {
            recipe.spots[i].radius = min(max(recipe.spots[i].radius * factor, 0.0008), 0.05)
        }
    }

    /// Click in spot mode: add a spot there with an automatically chosen source.
    func addSpot(atView p: CGPoint, viewSize: CGSize) {
        guard let center = sourcePoint(fromView: p, viewSize: viewSize, clamp: false) else { return }
        addSpot(atSource: center)
    }

    private func addSpot(atSource center: CGPoint) {
        let source = autoSource(center: center, radius: brushRadius)
        let spot = Spot(center: center, source: source, radius: brushRadius)
        recipe.spots.append(spot)
        selectedSpotID = spot.id
    }

    /// View point → source-normalised point. Outside the frame: nil, or clamped to its edge.
    private func sourcePoint(fromView p: CGPoint, viewSize: CGSize, clamp: Bool) -> CGPoint? {
        guard var n = framedNormalized(fromView: p, viewSize: viewSize),
              let aspect = orientedAspect else { return nil }
        if clamp {
            n = CGPoint(x: min(max(n.x, 0), 1), y: min(max(n.y, 0), 1))
        } else if !(0...1).contains(n.x) || !(0...1).contains(n.y) {
            return nil
        }
        return recipe.geometry.sourcePoint(fromFramed: n, aspect: aspect)
    }

    /// Distance between two source-normalised points, in source preview pixels.
    private func sourcePixelDistance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        guard let e = currentDecode?.image.extent else { return 0 }
        return hypot((a.x - b.x) * e.width, (a.y - b.y) * e.height)
    }

    // MARK: Brush strokes

    /// Stroke being painted (source-normalised points), drawn by the overlay until release.
    private(set) var paintingStroke: [CGPoint]?

    func beginStroke(atView p: CGPoint, viewSize: CGSize) {
        guard sourcePoint(fromView: p, viewSize: viewSize, clamp: false) != nil else { return }
        paintingStroke = []
        continueStroke(atView: p, viewSize: viewSize)
    }

    func continueStroke(atView p: CGPoint, viewSize: CGSize) {
        guard paintingStroke != nil,
              let s = sourcePoint(fromView: p, viewSize: viewSize, clamp: true) else { return }
        let brushPx = brushRadius * (sourceLongEdgePreview ?? 1)
        if let last = paintingStroke?.last, sourcePixelDistance(last, s) < max(brushPx * 0.25, 0.5) { return }
        paintingStroke?.append(s)
    }

    /// Release: a real stroke becomes a brush spot; a tiny one becomes an ordinary disc.
    func endStroke() {
        guard let pts = paintingStroke else { return }
        paintingStroke = nil
        let brushPx = brushRadius * (sourceLongEdgePreview ?? 1)
        let length = zip(pts, pts.dropFirst()).reduce(0) { $0 + sourcePixelDistance($1.0, $1.1) }
        if pts.count >= 2 && length >= brushPx * 0.5 {
            addStroke(pts)
        } else if let p = pts.first {
            addSpot(atSource: p)
        }
    }

    /// ⇧-click: straight stroke from the end of the selected (or last) spot to the click.
    func addLine(toView p: CGPoint, viewSize: CGSize) {
        guard let end = sourcePoint(fromView: p, viewSize: viewSize, clamp: false) else { return }
        let from = recipe.spots.first(where: { $0.id == selectedSpotID }) ?? recipe.spots.last
        guard let start = from?.end else { addSpot(atSource: end); return }
        addStroke([start, end])
    }

    private func addStroke(_ pts: [CGPoint]) {
        let off = autoStrokeOffset(pts, radius: brushRadius)
        let spot = Spot(center: pts[0], source: CGPoint(x: pts[0].x + off.dx, y: pts[0].y + off.dy),
                        radius: brushRadius, path: pts)
        recipe.spots.append(spot)
        selectedSpotID = spot.id
    }

    /// Clone offset for a stroke, searched like `autoSource`; fallback 3 radii across the stroke.
    private func autoStrokeOffset(_ pts: [CGPoint], radius: CGFloat, excluding id: UUID? = nil) -> CGVector {
        let base: CIImage? = (fullRes?.url == selection ? fullRes?.image : nil) ?? currentDecode?.image
        let others = recipe.spots.filter { $0.id != id }
        if let img = base,
           let off = Analyzer.findStrokeSource(in: Pipeline.spotted(img, others), path: pts, radius: radius) {
            return off
        }
        let e = currentDecode?.image.extent ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let L = max(e.width, e.height)
        let a = pts.first!, b = pts.last!
        var nx = -(b.y - a.y) * e.height, ny = (b.x - a.x) * e.width      // perpendicular, pixels
        let len = max(hypot(nx, ny), 1e-6)
        if len < 1e-3 { nx = 1; ny = 0 } else { nx /= len; ny /= len }
        return CGVector(dx: nx * 3 * radius * L / e.width, dy: ny * 3 * radius * L / e.height)
    }

    /// Best nearby source, searched on the full-res decode if it's loaded, else the preview.
    /// (Searched on the image *with* earlier spots applied, so repairs can chain.)
    private func autoSource(center: CGPoint, radius: CGFloat) -> CGPoint {
        let base: CIImage? = {
            if let fullRes, fullRes.url == selection { return fullRes.image }
            return currentDecode?.image
        }()
        if let img = base,
           let s = Analyzer.findCloneSource(in: Pipeline.spotted(img, recipe.spots),
                                            center: center, radius: radius) {
            return s
        }
        // Fallback: three radii to the right in the source image.
        let e = currentDecode?.image.extent ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let L = max(e.width, e.height)
        return CGPoint(x: min(center.x + 3 * radius * L / e.width, 1), y: center.y)
    }

    func selectSpot(_ id: UUID?) { selectedSpotID = id }

    /// Move a spot (or just its source) to a view point.
    func moveSpot(_ id: UUID, sourceOnly: Bool, toView p: CGPoint, viewSize: CGSize, keepOffset: CGVector) {
        guard let i = recipe.spots.firstIndex(where: { $0.id == id }),
              let n = framedNormalized(fromView: p, viewSize: viewSize),
              let aspect = orientedAspect else { return }
        let pt = recipe.geometry.sourcePoint(fromFramed: n, aspect: aspect)
        if sourceOnly {
            recipe.spots[i].source = pt
        } else {
            recipe.spots[i].move(to: pt, sourceOffset: keepOffset)      // strokes keep their shape
        }
    }

    /// Re-run the automatic source search for the selected spot.
    func reAutoSourceSelected() {
        guard let id = selectedSpotID, let i = recipe.spots.firstIndex(where: { $0.id == id }) else { return }
        let s = recipe.spots[i]
        if s.isStroke, let path = s.path {
            let off = autoStrokeOffset(path, radius: s.radius, excluding: s.id)
            recipe.spots[i].source = CGPoint(x: s.center.x + off.dx, y: s.center.y + off.dy)
            return
        }
        var others = recipe
        others.spots.remove(at: i)
        if let img = (fullRes?.url == selection ? fullRes?.image : currentDecode?.image),
           let src = Analyzer.findCloneSource(in: Pipeline.spotted(img, others.spots),
                                              center: s.center, radius: s.radius) {
            recipe.spots[i].source = src
        }
    }

    func deleteSelectedSpot() {
        guard let id = selectedSpotID else { return }
        recipe.spots.removeAll { $0.id == id }
        selectedSpotID = recipe.spots.last?.id
    }

    func clearSpots() {
        recipe.spots = []
        selectedSpotID = nil
    }

    // MARK: - Straighten

    /// Width / height of the oriented frame (straighten works on this canvas).
    var orientedAspect: CGFloat? {
        orientedImage.map { $0.extent.width / max($0.extent.height, 1) }
    }

    func setStraighten(_ degrees: Float) {
        guard let aspect = orientedAspect else { return }
        recipe.geometry.setStraighten(degrees, aspect: aspect)
        refreshInversion()
    }

    /// Level a line drawn on the displayed (already straightened) frame. Points in view
    /// coordinates (y-down); the uniform fit scale doesn't change angles.
    /// Within ±45° of horizontal it is levelled to horizontal, otherwise to vertical.
    func straighten(lineFrom p0: CGPoint, to p1: CGPoint) {
        let dx = p1.x - p0.x, dy = -(p1.y - p0.y)            // to y-up
        guard hypot(dx, dy) > 10 else { return }
        var a = atan2(dy, dx) * 180 / .pi                    // −180…180
        if a > 90 { a -= 180 } else if a <= -90 { a += 180 } // a line has no direction
        let correction: CGFloat = abs(a) <= 45 ? -a : (a > 0 ? 90 - a : -90 - a)
        setStraighten(recipe.geometry.straighten + Float(correction))
        tool = .none
    }

    // MARK: - Copy / paste settings

    struct PasteOptions: Equatable, Codable {
        var mode = true             // negative scan / digital positive
        var orientation = true      // 90° turns, flip, straighten
        var crop = false
        var baseArea = true
        var inversion = true        // range + density points (auto stays auto)
        var exposure = true
        var whiteBalance = true
        var levels = true
        var colorMix = true
        var blackWhite = true
        var presence = true
        var sharpen = true
        var paper = true
        var curves = true
        var layers = false          // local adjustment layers (masks are in source coords)
        var shootingData = false    // lens, aperture, shutter, focal length (not date/caption)

        init() {}

        /// Tolerant decoding (saved presets): a missing key keeps its default.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func b(_ k: CodingKeys, _ d: Bool) throws -> Bool { try c.decodeIfPresent(Bool.self, forKey: k) ?? d }
            let d = PasteOptions()
            mode = try b(.mode, d.mode)
            orientation = try b(.orientation, d.orientation)
            crop = try b(.crop, d.crop)
            baseArea = try b(.baseArea, d.baseArea)
            inversion = try b(.inversion, d.inversion)
            exposure = try b(.exposure, d.exposure)
            whiteBalance = try b(.whiteBalance, d.whiteBalance)
            levels = try b(.levels, d.levels)
            colorMix = try b(.colorMix, d.colorMix)
            blackWhite = try b(.blackWhite, colorMix)       // presets from before 1.9
            presence = try b(.presence, d.presence)
            sharpen = try b(.sharpen, d.sharpen)
            paper = try b(.paper, d.paper)
            curves = try b(.curves, d.curves)
            layers = try b(.layers, d.layers)
            shootingData = try b(.shootingData, d.shootingData)
        }

        /// Defaults for a new development preset: the look, not the frame-specific parts.
        static var presetDefaults: PasteOptions {
            var o = PasteOptions()
            o.orientation = false
            o.baseArea = false
            return o
        }
    }

    private(set) var clipboard: EditRecipe?
    var pasteOptions = PasteOptions()
    var isPasteSheetShown = false

    /// Saved development presets (see DevPresets.swift).
    var devPresets: [DevPreset] = DevPresetStore.loadAll()
    var isSavePresetSheetShown = false

    func saveDevPreset(named name: String, options: PasteOptions) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        var r = recipe
        r.spots = []                    // never part of a preset
        r.inversion.base = nil          // each frame measures its own base
        r.rawVersion = nil              // each frame keeps its own
        do {
            try DevPresetStore.save(name: n, file: .init(options: options, recipe: r))
            isSavePresetSheetShown = false
            reloadDevPresets()
        } catch {
            errorMessage = "Couldn't save preset “\(n)”: \(error.localizedDescription)"
        }
    }

    func copySettings() { clipboard = recipe }

    func showPasteSheet() {
        guard clipboard != nil, selection != nil else { return }
        isPasteSheetShown = true
    }

    func pasteSettings(toAll: Bool) {
        guard let src = clipboard else { return }
        isPasteSheetShown = false
        applySettings(src, options: pasteOptions, toAll: toAll)
    }

    /// Paste `src` (clipboard or a development preset) into the selected frame or the whole roll.
    func applySettings(_ src: EditRecipe, options: PasteOptions, toAll: Bool, isPreset: Bool = false) {
        let targets = toAll ? files : (selection.map { [$0] } ?? [])
        for url in targets {
            let target = recipes[url] ?? EditRecipe()
            var src = src
            // A preset with automatic points keeps the frame's inversion space, so presets saved
            // before 1.4 don't switch new frames back to sRGB. (Manual points need their space.)
            if isPreset, src.inversion.autoPoints { src.inversion.space = target.inversion.space }
            // Likewise its rendering: Highlights and the base curve then work as in the frame's others.
            if isPreset { src.toneSpace = target.isPositive ? target.toneSpace : .rec2020 }
            recipes[url] = pasted(src, into: target, options: options)
        }
        refreshInversion()          // current frame now; others re-measure when opened
    }

    private func pasted(_ s: EditRecipe, into target: EditRecipe, options: PasteOptions? = nil) -> EditRecipe {
        let o = options ?? pasteOptions
        var r = target
        if o.mode { r.source = s.source }
        // Highlights and the base curve only look the same in the same rendering.
        if s.isPositive, r.isPositive, o.exposure || o.paper || !target.isPositive { r.toneSpace = s.toneSpace }
        if o.orientation {
            r.geometry.quarterTurns = s.geometry.quarterTurns
            r.geometry.flipHorizontal = s.geometry.flipHorizontal
            r.geometry.straighten = s.geometry.straighten
        }
        if o.crop { r.geometry.crop = s.geometry.crop }
        if o.baseArea {
            r.inversion.baseRect = s.inversion.baseRect
            r.inversion.base = nil                     // each frame measures its own base
        }
        if o.inversion {
            r.inversion.range = s.inversion.range
            r.inversion.autoPoints = s.inversion.autoPoints
            r.inversion.pointSource = s.inversion.pointSource
            r.inversion.space = s.inversion.space
            if r.inversion.standalone != s.inversion.standalone {
                r.inversion.standalone = s.inversion.standalone
                r.inversion.base = nil                 // other decode, other base: measure again
            }
            if !s.inversion.autoPoints {
                r.inversion.dBlack = s.inversion.dBlack
                r.inversion.dWhite = s.inversion.dWhite
            }
        }
        if o.exposure {
            r.tone.exposureEV = s.tone.exposureEV
            r.tone.contrast = s.tone.contrast
            r.tone.clarity = s.tone.clarity
        }
        if o.whiteBalance {
            r.tone.temperature = s.tone.temperature
            r.tone.tint = s.tone.tint
            if r.isPositive { r.rawWhiteBalance = s.rawWhiteBalance }
        }
        if o.exposure {
            r.tone.highlights = s.tone.highlights
            r.tone.shadows = s.tone.shadows
            if s.isPositive, s.raisesShadows { r.shadowStyle = s.shadowStyle }
        }
        if o.levels { r.tone.levels = s.tone.levels }
        if o.colorMix { r.color = s.color }
        if o.blackWhite { r.blackWhite = s.blackWhite }
        if o.presence { r.presence = s.presence }
        if o.sharpen {
            r.sharpen = s.sharpen
            if r.isPositive { r.denoise = s.denoise; r.grain = s.grain; r.removeFringes = s.removeFringes }
        }
        if o.paper { r.paper = s.paper }
        else if o.mode, s.source != target.source { r = Self.switched(r, to: r.source) }
        if o.curves { r.curves = s.curves }
        if o.layers { r.layers = s.layers.map { var l = $0; l.id = UUID(); return l } }
        if o.layers, s.isPositive, s.layers.contains(where: { $0.shadows > 0 }) { r.shadowStyle = s.shadowStyle }
        if o.shootingData {
            r.meta.lens = s.meta.lens
            r.meta.aperture = s.meta.aperture
            r.meta.shutter = s.meta.shutter
            r.meta.focalLength = s.meta.focalLength
        }
        return r
    }

    /// Paste into a specific frame (list context menu).
    func pasteSettings(into url: URL) {
        guard let src = clipboard else { return }
        recipes[url] = pasted(src, into: recipes[url] ?? EditRecipe())
        if url == selection { refreshInversion() }
    }

    /// Manual edit of a density point switches the frame from auto to manual points.
    func setDensityPoint(white: Bool, channel: Int, value: Float) {
        recipe.inversion.autoPoints = false
        if white { recipe.inversion.dWhite[channel] = value } else { recipe.inversion.dBlack[channel] = value }
    }

    // MARK: - Histogram

    private(set) var histogram: Histogram?

    /// Changes whenever the displayed pixels may have changed; drives `.task(id:)`.
    struct HistogramKey: Equatable {
        var decodeID: UUID?
        var isClean: Bool
        var recipe: EditRecipe
        var showNegative: Bool
        var showBefore: Bool
        var showReference: Bool
        var tool: EditTool
        var output: ExportSettings.Format
    }

    var histogramKey: HistogramKey {
        HistogramKey(decodeID: currentDecode?.id, isClean: currentDecode?.clean != nil,
                     recipe: recipe.rendering, showNegative: showNegative,
                     showBefore: showBefore, showReference: showReferenceFlash && referenceImage != nil,
                     tool: tool, output: exportSettings.format)
    }

    @ObservationIgnored private var isMeasuringHistogram = false
    @ObservationIgnored private var histogramIsStale = false

    /// Measure the shown picture in the background. During a drag one measurement runs at a time,
    /// with a pause in between, so it takes little from the preview; the last change always counts.
    func updateHistogram() {
        histogramIsStale = true
        guard !isMeasuringHistogram else { return }
        isMeasuringHistogram = true
        Task {
            while histogramIsStale {
                histogramIsStale = false
                let image = shownImage(clip: false)
                let start = ContinuousClock.now
                let new = await Task.detached(priority: .utility) { image.flatMap { Analyzer.histogram($0) } }.value
                if new != histogram { histogram = new }
                // It shares the GPU with the preview: the heavier the photo, the longer the pause.
                try? await Task.sleep(for: max(.milliseconds(150), (ContinuousClock.now - start) * 8))
            }
            isMeasuringHistogram = false
        }
    }

    // MARK: - Loupe / 1:1

    static let loupeZooms: [CGFloat] = [1, 2, 4]
    static let loupeRadius: CGFloat = 140

    /// Full-resolution linear decode of the selected frame (≈290 MB), loaded on demand.
    private(set) var fullRes: DecodedRaw?
    private(set) var isLoadingFullRes = false
    /// What is wanted (loading or loaded), and what `fullRes` was actually decoded with.
    @ObservationIgnored private var fullResKey: FullResKey?
    @ObservationIgnored private var fullResLoadedKey: FullResKey?
    @ObservationIgnored private var fullResTask: Task<Void, Never>?
    /// Decodes whose noise-free copy is being made.
    @ObservationIgnored private var cleaning = Set<UUID>()

    private struct FullResKey: Equatable {
        let url: URL
        let settings: DecodeSettings
        let mode: DecodeMode

        /// Same picture apart from noise reduction and colour fringes: good enough to keep showing while the new
        /// decode is on its way. (A different white balance is not; the preview is closer then.)
        func differsOnlyInNoiseReduction(from o: FullResKey) -> Bool {
            var a = settings, b = o.settings
            a.luminanceNR = 0; a.colorNR = 0; a.removeFringes = nil
            b.luminanceNR = 0; b.colorNR = 0; b.removeFringes = nil
            return url == o.url && mode == o.mode && a == b
        }
    }

    /// Cursor position over the preview (points, y-down) and normalised in the displayed image.
    private(set) var hoverViewPoint: CGPoint?
    private(set) var hoverNormalized: CGPoint?

    private(set) var loupeKeyHeld = false
    private(set) var loupeOptionHeld = false
    private(set) var loupeZoom: CGFloat = 1
    private(set) var actualSize = false
    /// Sizes of the whole-picture view, relative to fit, and the current one. Below 1 the
    /// picture sits smaller on the surround, to judge it as a whole.
    static let fitZooms: [CGFloat] = [0.5, 0.7, 0.85, 1]
    private(set) var fitZoom: CGFloat = 1
    var actualCenter = CGPoint(x: 0.5, y: 0.5)

    /// Space held: drag pans the 1:1 view in any tool (in the spot tool a plain drag paints).
    private(set) var spaceHeld = false

    @ObservationIgnored private var zDownAt: Date?
    @ObservationIgnored private var scrollAccumulator: CGFloat = 0

    var isLoupeVisible: Bool {
        (loupeKeyHeld || loupeOptionHeld) && !actualSize && magnifierTool && hoverNormalized != nil
    }

    /// Image + scale used for magnification: full-res when ready, else the (blurry) preview.
    private var detailSource: (image: CIImage, scale: CGFloat, isFull: Bool)? {
        if let fullRes, let have = fullResLoadedKey, let want = currentKey,
           have.differsOnlyInNoiseReduction(from: want) {
            return (processed(fullRes, scale: CGFloat(fullRes.scale), clip: showClipping), 1, true)
        }
        guard let decode = currentDecode else { return nil }
        return (processed(decode, scale: CGFloat(decode.scale), clip: showClipping),
                CGFloat(decode.scale), false)
    }

    /// Tools during which the loupe / 1:1 view are available.
    var magnifierTool: Bool { tool == .none || tool == .spot }

    var detailRequest: DetailRequest? {
        guard magnifierTool else { return nil }
        if actualSize, let src = detailSource {
            return DetailRequest(kind: .actual, image: src.image, center: actualCenter,
                                 pixelZoom: loupeZoom / src.scale, isFullRes: src.isFull)
        }
        if isLoupeVisible, let p = hoverViewPoint, let n = hoverNormalized, let src = detailSource {
            return DetailRequest(kind: .loupe(viewPoint: p, radius: Self.loupeRadius),
                                 image: src.image, center: n,
                                 pixelZoom: loupeZoom / src.scale, isFullRes: src.isFull)
        }
        return nil
    }

    /// Size of the full-res processed image (for 1:1 panning maths).
    var detailImageSize: CGSize? { detailSource?.image.extent.size }
    var detailIsFullRes: Bool { detailSource?.isFull ?? false }

    private var currentKey: FullResKey? {
        selection.map { FullResKey(url: $0, settings: rollDecode.forFrame(recipe),
                                   mode: showsAppleDefault ? .appleDefault : .neutralLinear) }
    }

    /// Frame of the preview in window coordinates (SwiftUI global, top-left origin).
    @ObservationIgnored var previewFrameInWindow: CGRect = .null

    /// Scroll/pinch pan or zoom the photo only when the pointer is over the preview, so the
    /// inspector and the filmstrip still scroll normally while the photo is zoomed in.
    private func isOverPreview(_ event: NSEvent) -> Bool {
        guard let content = event.window?.contentView else { return false }
        let p = event.locationInWindow
        let topLeft = CGPoint(x: p.x, y: content.bounds.height - p.y)
        return previewFrameInWindow.contains(topLeft)
    }

    func updateHover(_ point: CGPoint?, viewSize: CGSize) {
        guard let point, let img = displayImage, magnifierTool else {
            hoverViewPoint = nil; hoverNormalized = nil; return
        }
        if actualSize {
            hoverViewPoint = point
            hoverNormalized = framedNormalized(fromView: point, viewSize: viewSize)
            return
        }
        let fit = FitLayout.fitRect(content: img.extent.size, in: viewSize, zoom: fitZoom)
        guard fit.contains(point) else {
            hoverViewPoint = nil; hoverNormalized = nil; return
        }
        hoverViewPoint = point
        hoverNormalized = CGPoint(x: (point.x - fit.minX) / fit.width,
                                  y: 1 - (point.y - fit.minY) / fit.height)
    }

    func toggleActualSize() {
        if actualSize {
            actualSize = false
        } else {
            actualCenter = hoverNormalized ?? CGPoint(x: 0.5, y: 0.5)
            actualSize = true
            ensureFullRes()
        }
    }

    func exitActualSize() { actualSize = false }

    /// Step the magnification (shared by the loupe and the 1:1 view): +1 = in, −1 = out.
    func stepZoom(_ direction: Int) {
        let zooms = Self.loupeZooms
        let i = zooms.firstIndex(of: loupeZoom) ?? 0
        loupeZoom = zooms[min(max(i + direction, 0), zooms.count - 1)]
    }

    private func stepFitZoom(_ direction: Int) {
        let zooms = Self.fitZooms
        let i = zooms.firstIndex(of: fitZoom) ?? zooms.count - 1
        fitZoom = zooms[min(max(i + direction, 0), zooms.count - 1)]
    }

    /// + / − and pinch. The loupe keeps its own zoom; otherwise one ladder:
    /// 50 · 70 · 85 % of fit → fit → 100 · 200 · 400 % pixels. Tools without the magnifier
    /// (crop, masks…) stay on the part up to fit.
    func stepView(_ direction: Int) {
        if !magnifierTool {
            stepFitZoom(direction)
        } else if isLoupeVisible {
            stepZoom(direction)
        } else if actualSize {
            if direction < 0, loupeZoom == Self.loupeZooms[0] {
                actualSize = false
                fitZoom = 1
            } else {
                stepZoom(direction)
            }
        } else if direction > 0, fitZoom >= 1 {
            loupeZoom = Self.loupeZooms[0]
            toggleActualSize()
        } else {
            stepFitZoom(direction)
        }
    }

    /// Zoom steps asked for by an event: ±1, 0 (a pinch still building up), nil = not a zoom event.
    private func zoomSteps(_ event: NSEvent) -> Int? {
        switch event.type {
        // Works with Z held, unlike trackpad scrolling, which macOS suppresses while a letter
        // key is down (palm rejection).
        case .keyDown where event.modifierFlags.intersection([.command, .control]).isEmpty:
            switch event.charactersIgnoringModifiers {
            case "=", "+": return 1
            case "-", "_": return -1
            default: return nil
            }
        case .magnify where isOverPreview(event):
            scrollAccumulator += event.magnification * 6
            guard abs(scrollAccumulator) >= 1 else { return 0 }
            defer { scrollAccumulator = 0 }
            return scrollAccumulator > 0 ? 1 : -1
        default:
            return nil
        }
    }

    /// The magnifier is (being) used, so the full-resolution decode must follow every change.
    private var needsFullRes: Bool { actualSize || loupeKeyHeld || loupeOptionHeld }

    /// Pan the 1:1 view by a scroll delta in points (trackpad two-finger scroll).
    private func pan(byScroll dx: CGFloat, _ dy: CGFloat) {
        guard let src = detailSource else { return }
        let zoom = loupeZoom / src.scale
        let size = src.image.extent.size
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let du = -dx * scale / zoom / size.width
        let dv = dy * scale / zoom / size.height
        actualCenter = CGPoint(x: min(max(actualCenter.x + du, 0), 1),
                               y: min(max(actualCenter.y + dv, 0), 1))
    }

    /// Pan the 1:1 view by a drag translation in points.
    func pan(byPoints t: CGSize, from start: CGPoint, displayScale: CGFloat) {
        guard let src = detailSource else { return }
        let zoom = loupeZoom / src.scale
        let size = src.image.extent.size
        let du = -t.width * displayScale / zoom / size.width
        let dv = t.height * displayScale / zoom / size.height       // y-down drag → y-up centre
        actualCenter = CGPoint(x: min(max(start.x + du, 0), 1), y: min(max(start.y + dv, 0), 1))
    }

    /// Load the full-resolution decode for the current frame and settings, unless it is there or
    /// on its way. `delay` lets slider drags settle first.
    func ensureFullRes(delay: Duration = .zero) {
        guard let key = currentKey else { return }
        if fullResKey == key, isLoadingFullRes { return }
        dropFullResIfStale()
        fullResTask?.cancel()
        if fullResLoadedKey == key {            // e.g. a slider moved and moved back
            fullResKey = key
            isLoadingFullRes = false
            return
        }
        fullResKey = key
        isLoadingFullRes = true
        fullResTask = Task { [decoder] in
            defer { if fullResKey == key { isLoadingFullRes = false } }
            do {
                if delay > .zero { try await Task.sleep(for: delay) }
                var result = try await decoder.decode(url: key.url, settings: key.settings,
                                                      mode: key.mode, maxLongEdge: nil)
                try Task.checkCancellation()
                if recipe.liftsShadows, key.mode == .neutralLinear { result.clean = await result.cleaned() }
                guard !Task.isCancelled, fullResKey == key else { return }
                fullResLoadedKey = key
                fullRes = result
                ensureCleanShadows()
            } catch {
                guard !Task.isCancelled, fullResKey == key else { return }
                fullResKey = nil            // allow another try
                isLoadingFullRes = false
                errorMessage = "Full-resolution decode failed: \(error.localizedDescription)"
            }
        }
    }

    /// Make the noise-free copies smart Shadows need, in the background, when the slider is first
    /// raised. Until they are there the lift shows with its noise (well under a second).
    private func ensureCleanShadows() {
        guard recipe.liftsShadows, !showsAppleDefault else { return }
        for path in [\AppModel.preview, \AppModel.fullRes] {
            guard let decode = self[keyPath: path], decode.url == selection, decode.clean == nil,
                  cleaning.insert(decode.id).inserted else { continue }
            Task {
                let clean = await decode.cleaned()
                cleaning.remove(decode.id)
                if self[keyPath: path]?.id == decode.id { self[keyPath: path]?.clean = clean }
            }
        }
    }

    /// Stop loading a full-res copy nobody wants any more, and free the loaded one unless it can
    /// stand in until its replacement arrives (only the noise reduction or the fringe correction changed).
    private func dropFullResIfStale() {
        let want = currentKey
        if fullResKey != want {
            fullResTask?.cancel()
            fullResKey = nil
            isLoadingFullRes = false
        }
        if let have = fullResLoadedKey, want.map({ have.differsOnlyInNoiseReduction(from: $0) }) != true {
            fullRes = nil
            fullResLoadedKey = nil
        }
    }

    /// Keyboard/scroll handling for the loupe. Returns true if the event was consumed.
    func handle(_ event: NSEvent) -> Bool {
        guard NSApp.keyWindow != nil else { return false }
        // The Help window is just text: its keys and scrolls must not drive the editor.
        // Neither may the Retag window's.
        let windowTitle = (event.window ?? NSApp.keyWindow)?.title
        if windowTitle == HelpWindow.title || windowTitle == RetagWindow.title { return false }
        let isKey = event.type == .keyDown || event.type == .keyUp
        // Typing in a text field (shooting data, slider values): never steal its keys.
        if isKey, NSApp.keyWindow?.firstResponder is NSText { return false }

        if isCleanUpSheetShown { return isKey && handleCleanUpKey(event) }

        // G / E switch grid and loupe; in the grid only its own keys apply.
        if isKey, handleGridKey(event) { return true }
        if isKey, handlePickKey(event) { return true }
        if isKey, handleToolKey(event) { return true }
        if viewMode == .grid { return false }

        // Return / Enter applies the crop.
        if event.type == .keyDown, tool == .crop, event.keyCode == 36 || event.keyCode == 76 {
            tool = .none
            return true
        }

        if isKey, handleInfoKey(event) { return true }
        if isKey, handleLayerKey(event) { return true }

        // Spot tool keys: [ ] brush size, ⌫ delete selected, Return to finish.
        if tool == .spot, event.type == .keyDown {
            switch event.keyCode {
            case 51 where !event.modifierFlags.contains(.command), 117: deleteSelectedSpot(); return true
            case 36, 76: tool = .none; return true
            default: break
            }
            switch event.charactersIgnoringModifiers {
            case "[": resizeBrush(1 / 1.25); return true
            case "]": resizeBrush(1.25); return true
            default: break
            }
        }

        if currentDecode != nil, let steps = zoomSteps(event) {
            if steps != 0 { stepView(steps) }
            return true
        }

        guard magnifierTool, currentDecode != nil else { return false }

        // Hold \ = before (plain inversion); J toggles the clipping overlay. No modifiers
        // (⌘\ is Show Negative, ⌘J used to be the spot tool), and not while typing in a value field.
        if isKey, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           !(NSApp.keyWindow?.firstResponder is NSText) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "\\":
                if event.type == .keyDown {
                    if !event.isARepeat { showBefore = true }
                } else {
                    showBefore = false
                }
                return true
            case "j":
                if event.type == .keyDown && !event.isARepeat { showClipping.toggle() }
                return true
            // ⇧R pins the reference; hold R flashes it.
            case "r" where event.modifierFlags.contains(.shift):
                if event.type == .keyDown && !event.isARepeat { setReference() }
                return true
            case "r":
                if event.type == .keyDown {
                    if !event.isARepeat {
                        if referenceURL == nil {
                            errorMessage = "No reference frame — pin one with ⇧R."
                        } else {
                            showReferenceFlash = true
                        }
                    }
                } else {
                    showReferenceFlash = false
                    if errorMessage?.hasPrefix("No reference frame") == true { errorMessage = nil }
                }
                return true
            default:
                break
            }
        }

        // Space + drag pans (Photoshop convention). Not while typing in a text field.
        if isKey, event.keyCode == 49 {
            if event.type == .keyDown {
                if NSApp.keyWindow?.firstResponder is NSText { return false }
                if !event.isARepeat { spaceHeld = true }
                return true
            }
            if spaceHeld { spaceHeld = false; return true }
            return false
        }
        // NB: `characters…` may only be read on key events — on scroll/pinch/flags events it
        // raises an exception, which silently swallowed every scroll event app-wide.
        let plainZ = isKey
            && event.charactersIgnoringModifiers?.lowercased() == "z"
            && event.modifierFlags.intersection([.command, .control, .option]).isEmpty

        switch event.type {
        case .keyDown where plainZ:
            if !event.isARepeat {
                zDownAt = Date()
                loupeKeyHeld = true
                ensureFullRes()
            }
            return true
        case .keyUp where plainZ:
            loupeKeyHeld = false
            if let t = zDownAt, Date().timeIntervalSince(t) < 0.25 { toggleActualSize() }
            zDownAt = nil
            return true
        case .keyDown where event.keyCode == 53 && actualSize:      // Escape
            actualSize = false
            return true
        case .flagsChanged:
            let option = event.modifierFlags.contains(.option)
            if option != loupeOptionHeld {
                loupeOptionHeld = option
                if option { ensureFullRes() }
            }
            return false
        // 1:1 view: two-finger scroll pans.
        case .scrollWheel where actualSize && isOverPreview(event):
            let k: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
            pan(byScroll: event.scrollingDeltaX * k, event.scrollingDeltaY * k)
            return true
        // Loupe (e.g. with Option held, which palm rejection allows): scroll steps the zoom.
        case .scrollWheel where isLoupeVisible && isOverPreview(event):
            scrollAccumulator += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 12 : event.scrollingDeltaY
            if abs(scrollAccumulator) >= 1 {
                stepZoom(scrollAccumulator > 0 ? 1 : -1)
                scrollAccumulator = 0
            }
            return true
        default:
            return false
        }
    }

    /// Full-resolution output size for the current geometry.
    var outputPixelSize: CGSize? {
        currentDecode.map { Pipeline.outputSize(nativeSize: $0.nativeSize, open.geometry) }
    }

    /// Base sample rect in displayed orientation, for drawing.
    var orientedBaseRect: CGRect? {
        recipe.inversion.baseRect.map { recipe.geometry.orientedRect(fromSource: $0) }
    }

    // MARK: - Geometry commands

    func rotateClockwise() { recipe.geometry.rotateClockwise() }
    func rotateCounterClockwise() { recipe.geometry.rotateCounterClockwise() }
    func toggleFlip() { recipe.geometry.toggleFlip() }
    func resetCrop() { recipe.geometry.crop = Geometry().crop; refreshInversion() }
    func resetGeometry() { recipe.geometry = Geometry(); refreshInversion() }

    func toggleTool(_ t: EditTool) { tool = (tool == t) ? .none : t }

    // MARK: - Reset frame

    /// Start a frame from scratch (nil = the selected one). The roll's base, analysis and decode
    /// settings are not touched. Undoable with ⌘Z.
    func resetFrame(_ url: URL? = nil, undo: UndoManager? = NSApplication.shared.keyWindow?.undoManager) {
        guard let url = url ?? selection else { return }
        var fresh = (recipes[url] ?? EditRecipe()).fresh
        if Panorama.isPanorama(url), let p = try? Panorama.load(url) { fresh.geometry.crop = p.fullCrop() }
        replaceRecipe(of: url, with: fresh, undo: undo, action: "Reset Frame")
        if url == selection {
            showNegative = false
            selectedLayerID = nil
        }
    }

    /// Smart Auto: a starting point for the selected digital photo (see `SmartAuto`). Sets Exposure,
    /// Highlights, Shadows and the master black level, nothing else. Undoable with ⌘Z.
    func smartAuto(undo: UndoManager? = NSApplication.shared.keyWindow?.undoManager) {
        guard canSmartAuto, let url = selection, let decode = currentDecode else { return }
        let old = recipe
        let framed = Pipeline.framed(decode.image, old)
        isSmartAutoRunning = true
        Task {
            let new = await Task.detached(priority: .userInitiated) {
                SmartAuto.adjusted(old, linear: framed)
            }.value
            isSmartAutoRunning = false
            // The user moved a slider meanwhile: their edit wins.
            guard (recipes[url] ?? EditRecipe()) == old else { return }
            guard let new else {
                if url == selection { errorMessage = "Smart Auto can't measure this photo." }
                return
            }
            replaceRecipe(of: url, with: new, undo: undo, action: "Smart Auto")
        }
    }

    private(set) var isSmartAutoRunning = false

    var canSmartAuto: Bool { open.isPositive && currentDecode != nil && !isSmartAutoRunning }

    /// Swap in a whole recipe. Undo and redo each put back exactly what they replaced, so
    /// edits made after a reset come back with Redo.
    private func replaceRecipe(of url: URL, with new: EditRecipe, undo: UndoManager?, action: String) {
        guard files.contains(url) else { return }        // another roll was opened since
        let old = recipes[url] ?? EditRecipe()
        guard old != new else { return }
        undo?.registerUndo(withTarget: self) { [weak undo] model in
            MainActor.assumeIsolated {
                model.selection = url                    // show what changes
                model.replaceRecipe(of: url, with: old, undo: undo, action: action)
            }
        }
        undo?.setActionName(action)
        if url == selection {
            tool = .none
            // Keep the selected layer unless it is gone.
            if !new.layers.contains(where: { $0.id == selectedLayerID }) { selectedLayerID = nil }
        }
        recipes[url] = new
        if url == selection { refreshInversion() }       // others re-measure when opened
    }

    // MARK: - Inversion commands

    /// `orientedRect` is normalised in the displayed orientation (from the overlay).
    func sampleBase(orientedRect: CGRect) {
        recipe.inversion.baseRect = recipe.geometry.sourceRect(fromOriented: orientedRect)
        tool = .none
        showNegative = false
        refreshInversion()
    }

    /// Copy this frame's base-sample position to every frame of the roll. Each frame then
    /// measures its own base RGB at that position when it is decoded.
    func copyBaseAreaToAllFrames() {
        guard let rect = recipe.inversion.baseRect else { return }
        for url in files where url != selection {
            var r = recipes[url] ?? EditRecipe()
            r.inversion.baseRect = rect
            r.inversion.base = nil
            recipes[url] = r
        }
    }

    func remeasurePoints() {
        recipe.inversion.autoPoints = true
        refreshInversion()
    }

    /// Remove this frame's own base sample. With a roll base the frame falls back to it.
    func clearBase() {
        recipe.inversion.baseRect = nil
        recipe.inversion.base = nil
        refreshInversion()
    }

    /// Automatic points from `source` (leaves manual mode).
    func setPointSource(_ source: PointSource) {
        recipe.inversion.pointSource = source
        recipe.inversion.autoPoints = true
        refreshInversion()
    }

    /// Re-measure the film base (from its rect, or the roll base) and, if auto, the density
    /// points on the current decode of `url`. Cheap (~tens of ms) on the 2560 px preview.
    func refreshInversion(for url: URL? = nil) {
        guard let url = url ?? selection,
              let decode = preview, decode.url == url else { return }
        var r = recipes[url] ?? EditRecipe()
        guard !r.isPositive else { return }          // digital frame: nothing to measure
        let name = url.lastPathComponent

        let base: SIMD3<Float>
        if let srcRect = r.inversion.baseRect {
            let e = decode.image.extent
            let px = CGRect(x: e.minX + srcRect.minX * e.width, y: e.minY + srcRect.minY * e.height,
                            width: srcRect.width * e.width, height: srcRect.height * e.height)
            guard let measured = Analyzer.average(decode.image, in: px) else {
                errorMessage = "Film-base sample is empty or clipped — sample a larger clear area."
                return
            }
            base = measured
            // The roll base's own frame keeps the roll base current for free (not a Single frame:
            // its decode isn't the roll's).
            if !r.inversion.standalone, var rb = rollBase, rb.frame == name, rb.rect == srcRect,
               rb.rgb != measured || rb.decode != rollDecode {
                rb.rgb = measured
                rb.decode = rollDecode
                rollBaseTask?.cancel()
                rollBase = rb
            }
        } else if r.inversion.standalone {
            // Manual points belong to the stand-in base they were set with: keep it.
            let kept = r.inversion.autoPoints ? nil : r.inversion.base
            guard let b = kept ?? Analyzer.clearestFilm(Pipeline.framed(decode.image, r)) else { return }
            base = b
        } else if let rb = rollBaseRGB {
            base = rb
        } else {
            // No base of its own and no (current) roll base: not invertible (yet).
            if recipes[url] != nil, r.inversion.base != nil {
                r.inversion.base = nil
                recipes[url] = r
            }
            return
        }
        r.inversion.base = base

        if r.inversion.autoPoints,
           let auto = PointResolver.automatic(r.inversion, framed: Pipeline.framed(decode.image, r),
                                              base: base, roll: rollAnalysis(for: r)) {
            r.inversion.dBlack = auto.points.black
            r.inversion.dWhite = auto.points.white
            if neutralTrust[url] != auto.neutralTrust { neutralTrust[url] = auto.neutralTrust }
        }
        if recipes[url] != r { recipes[url] = r }
        errorMessage = nil
    }

    /// Switch the primaries the selected frame is inverted in. Densities mean something else in
    /// the other space, so manual points go back to automatic.
    func setInversionSpace(_ space: InversionSpace) {
        guard selection != nil, recipe.inversion.space != space else { return }
        recipe.inversion.space = space
        recipe.inversion.autoPoints = true
        refreshInversion()
    }

    /// Convert this frame on its own (nothing from the roll), or hand it back to the roll.
    func setStandalone(_ on: Bool) {
        guard selection != nil, recipe.inversion.standalone != on else { return }
        var r = recipe
        r.inversion.standalone = on
        r.inversion.pointSource = on ? .neutral : .rollColor
        r.inversion.autoPoints = true
        r.inversion.base = nil
        recipe = r                       // re-decodes if the roll's decode isn't the default one
        refreshInversion()
    }

    // MARK: - Positive (digital photo) mode

    /// Switch the selected frame between negative scan and digital positive.
    func setSource(_ kind: SourceKind) {
        guard selection != nil, recipe.source != kind else { return }
        recipe = Self.switched(recipe, to: kind)
        tool = .none
        showNegative = false
        refreshInversion()
    }

    /// Switch every frame of the roll (opened or not) and remember it for new frames.
    func setSourceForRoll(_ kind: SourceKind) {
        var all = recipes
        for url in files {
            let r = all[url] ?? EditRecipe()
            if r.source != kind { all[url] = Self.switched(r, to: kind) }
        }
        recipes = all
        tool = .none
        showNegative = false
        refreshInversion()
    }

    /// Positive frames of the roll on the other rendering than the open one.
    var otherToneSpaceCount: Int {
        _ = rollRevision
        let space = open.toneSpace
        return _recipes.values.filter { $0.isPositive && $0.toneSpace != space }.count
    }

    /// Use this frame's positive rendering (Rec. 2020 or the old sRGB one) for the whole roll.
    func useToneSpaceForRoll() {
        let space = recipe.toneSpace
        var all = recipes
        for (u, r) in all where r.isPositive && r.toneSpace != space { all[u]?.toneSpace = space }
        recipes = all
    }

    /// The base look comes with the mode: switching to positive turns on the digital base curve
    /// (unless a curve is already set up); switching back removes it if it is untouched.
    nonisolated static func switched(_ r: EditRecipe, to kind: SourceKind) -> EditRecipe {
        var r = r
        let wasNegative = !r.isPositive
        r.source = kind
        switch kind {
        case .positive:
            if wasNegative { r.toneSpace = .rec2020 }       // no positive look to keep
            if !r.paper.enabled { r.paper = .digital }
        case .negative:
            if r.paper == .digital || r.paper.curve != .filmic { r.paper = Paper() }   // Slide and AgX are positive-only
            r.rawWhiteBalance = nil
            r.denoise = Denoise()
            r.removeFringes = false
            r.grain = Grain()
            r.blackWhite = BlackWhite()
        }
        return r
    }

    /// As-shot white balance of the open frame (from its last decode).
    var asShotWhiteBalance: RawWhiteBalance? {
        guard let p = currentDecode else { return nil }
        return RawWhiteBalance(temperature: p.asShotTemperature, tint: p.asShotTint)
    }

    /// The white balance the open positive frame is decoded with (its own, else as shot).
    var effectiveRawWhiteBalance: RawWhiteBalance? {
        open.rawWhiteBalance ?? asShotWhiteBalance
    }

    func setRawWhiteBalance(temperature: Float? = nil, tint: Float? = nil) {
        guard recipe.isPositive, var wb = effectiveRawWhiteBalance else { return }
        if let temperature { wb.temperature = temperature }
        if let tint { wb.tint = tint }
        recipe.rawWhiteBalance = wb
    }

    func resetRawWhiteBalanceToAsShot() { recipe.rawWhiteBalance = nil }

    // MARK: - Roll commands

    /// Roll base RGB, if it is valid for the current decode settings.
    var rollBaseRGB: SIMD3<Float>? {
        guard let b = rollBase, b.decode == rollDecode else { return nil }
        return b.rgb
    }

    /// The roll base for a frame that needs it: no sample of its own and not a Single frame.
    func rollBaseRGB(for r: EditRecipe) -> SIMD3<Float>? {
        r.inversion.baseRect == nil && !r.inversion.standalone ? rollBaseRGB : nil
    }

    /// The roll analysis a frame may use, in its inversion space.
    func rollAnalysis(for r: EditRecipe) -> RollAnalysis? {
        r.inversion.standalone ? nil : rollAnalysis?.inSpace(r.inversion.space)
    }

    /// The roll analysis the open frame may use.
    var openRollAnalysis: RollAnalysis? {
        open.inversion.standalone ? nil : rollAnalysis?.inSpace(open.inversion.space)
    }

    /// Can this frame be turned into a positive (shown as one, exported)?
    func hasBase(_ r: EditRecipe) -> Bool {
        r.isPositive || r.inversion.standalone || r.inversion.baseRect != nil || rollBaseRGB != nil
    }

    /// The selected frame's base becomes the roll base.
    func useBaseForRoll() {
        guard let url = selection, !recipe.inversion.standalone, let rect = recipe.inversion.baseRect,
              let rgb = recipe.inversion.base else { return }
        rollBase = RollBase(frame: originals[url] ?? url.lastPathComponent, rect: rect, rgb: rgb, decode: rollDecode)
    }

    var isRollBaseFrame: Bool {
        guard let url = selection, let rb = rollBase, !open.inversion.standalone else { return false }
        return rb.frame == (originals[url] ?? url.lastPathComponent) && rb.rect == open.inversion.baseRect
    }

    /// Roll base out of date after a decode change: re-measure it on a small decode of its frame.
    private func scheduleRollBaseRemeasure() {
        guard let rb = rollBase, rb.decode != rollDecode, let folder = folderURL else { return }
        rollBaseTask?.cancel()
        let url = folder.appendingPathComponent(rb.frame)
        let settings = rollDecode
        rollBaseTask = Task {
            try? await Task.sleep(for: .milliseconds(300))           // coalesce slider drags
            guard !Task.isCancelled else { return }
            let rgb: SIMD3<Float>? = await Task.detached(priority: .userInitiated) {
                guard let img = try? RawDecoder.smallLinearImage(url: url, settings: settings, maxLongEdge: 1200)
                else { return nil }
                let e = img.extent
                return Analyzer.average(img, in: CGRect(x: rb.rect.minX * e.width, y: rb.rect.minY * e.height,
                                                        width: rb.rect.width * e.width,
                                                        height: rb.rect.height * e.height))
            }.value
            guard !Task.isCancelled, settings == rollDecode, var cur = rollBase, cur.frame == rb.frame else { return }
            guard let rgb else {
                errorMessage = "Couldn't re-measure the roll base on \(rb.frame)."
                return
            }
            cur.rgb = rgb
            cur.decode = settings
            rollBase = cur
            refreshInversion()
        }
    }

    func isExcluded(_ url: URL) -> Bool { rollExcluded.contains(url.lastPathComponent) }

    func isPicked(_ url: URL) -> Bool { rollPicked.contains(url.lastPathComponent) }

    func togglePicked(_ url: URL) { rollPicked.formSymmetricDifference([url.lastPathComponent]) }

    func toggleExcluded(_ url: URL) {
        let n = url.lastPathComponent
        if rollExcluded.contains(n) { rollExcluded.remove(n) } else { rollExcluded.insert(n) }
        // Re-pool at once when every histogram is already in memory (no decoding needed).
        if rollAnalysis != nil, !isAnalysing,
           analysisCandidates().frames.allSatisfy({ histogramCache[$0.name]?.fingerprint == $0.fingerprint }) {
            analyseRoll()
        }
    }

    struct AnalysisCandidate {
        let url: URL
        let name: String
        let recipe: EditRecipe
        let fingerprint: String
    }

    /// Frames that go into the roll analysis: not excluded, cropped (an uncropped frame
    /// includes rebate and holder, which would wreck the percentiles), with a base.
    func analysisCandidates() -> (frames: [AnalysisCandidate], uncropped: Int, noBase: Int) {
        var out: [AnalysisCandidate] = []
        var uncropped = 0, noBase = 0
        let rb = rollBaseRGB != nil ? rollBase : nil
        _ = rollRevision
        for url in files {
            let name = url.lastPathComponent
            guard !rollExcluded.contains(name) else { continue }
            guard !FrameVersion.isRawVersion(url) else { continue }      // each negative counts once
            if let r = _recipes[url], !r.isPositive, r.inversion.standalone { continue }
            guard let r = _recipes[url], r.geometry.crop != Geometry().crop else { uncropped += 1; continue }
            guard !r.isPositive else { continue }        // digital frames aren't film
            guard !r.inversion.standalone else { continue }   // Single frame: on its own
            guard r.inversion.baseRect != nil || rb != nil else { noBase += 1; continue }
            out.append(AnalysisCandidate(url: url, name: name, recipe: r,
                                         fingerprint: Fingerprint.frame(r, decode: rollDecode, rollBase: rb)))
        }
        return (out, uncropped, noBase)
    }

    enum RollAnalysisState: Equatable { case none, current, stale }

    var rollAnalysisState: RollAnalysisState {
        guard let a = rollAnalysis else { return .none }
        let now = analysisCandidates().frames
        let current = Dictionary(uniqueKeysWithValues: now.map { ($0.name, $0.fingerprint) })
        return current == a.frames ? .current : .stale
    }

    /// Measure every candidate frame (small decode, cached per frame) and combine their points.
    func analyseRoll() {
        guard !isAnalysing else { return }
        let cands = analysisCandidates().frames
        guard !cands.isEmpty else {
            errorMessage = "Nothing to analyse — crop the frames and sample a film base (or set a roll base) first."
            return
        }
        let decode = rollDecode
        let rollRGB = rollBaseRGB
        isAnalysing = true
        analysisProgress = 0
        analysisTask = Task {
            defer { isAnalysing = false }
            var points: [String: FramePoints] = [:]
            var used: [String: String] = [:]
            var axes: [NeutralAxis] = [], wideAxes: [NeutralAxis] = []
            var widePoints: [FramePoints] = []
            func add(_ m: FrameMeasurement, _ c: AnalysisCandidate) {
                let p = m.hist.points()
                points[c.name] = FramePoints(black: p.black, white: p.white)
                widePoints.append(m.widePoints)
                if let a = m.axis { axes.append(a) }
                if let a = m.wideAxis { wideAxes.append(a) }
                used[c.name] = c.fingerprint
            }
            for (i, c) in cands.enumerated() {
                guard !Task.isCancelled else { return }
                if let cached = histogramCache[c.name], cached.fingerprint == c.fingerprint {
                    add(cached.m, c)
                } else {
                    let measured = await Task.detached(priority: .userInitiated) {
                        Self.measureFrame(url: c.url, recipe: c.recipe, decode: decode, rollBase: rollRGB)
                    }.value
                    if let measured {
                        histogramCache[c.name] = (c.fingerprint, measured)
                        add(measured, c)
                    }
                }
                analysisProgress = Double(i + 1) / Double(cands.count)
            }
            guard !Task.isCancelled, decode == rollDecode else { return }
            // Per-frame points, combined robustly (median white, lower-quartile black) so a few
            // over- or underexposed frames can't shift the whole roll. See `RollAnalysis`.
            guard let pts = RollAnalysis.combine(Array(points.values)) else {
                errorMessage = "Roll analysis failed — no frame could be measured."
                return
            }
            rollAnalysis = RollAnalysis(dBlack: pts.black, dWhite: pts.white, frames: used, date: Date(),
                                        framePoints: points,
                                        neutral: NeutralAxis.combine(axes, frameCount: points.count,
                                                                     black: pts.black.y, white: pts.white.y),
                                        wide: RollAnalysis.combine(widePoints).map { w in
                                            RollAnalysis.Wide(
                                                dBlack: w.black, dWhite: w.white,
                                                neutral: NeutralAxis.combine(wideAxes, frameCount: widePoints.count,
                                                                             black: w.black.y, white: w.white.y))
                                        })
            refreshInversion()
        }
    }

    func cancelAnalysis() {
        analysisTask?.cancel()
        analysisTask = nil
        isAnalysing = false
    }

    /// What the roll analysis measures on one frame, in both inversion spaces.
    struct FrameMeasurement {
        var hist: DensityHistogram          // sRGB
        var axis: NeutralAxis?              // sRGB
        var widePoints: FramePoints         // Rec. 2020
        var wideAxis: NeutralAxis?          // Rec. 2020
    }

    /// Small decode → base (own sample or roll base) → framed densities and neutral axes.
    nonisolated private static func measureFrame(url: URL, recipe: EditRecipe, decode: DecodeSettings,
                                                 rollBase: SIMD3<Float>?) -> FrameMeasurement? {
        guard let img = try? RawDecoder.smallLinearImage(url: url, settings: decode, maxLongEdge: 1200)
        else { return nil }
        let base: SIMD3<Float>
        if let r = recipe.inversion.baseRect {
            let e = img.extent
            guard let b = Analyzer.average(img, in: CGRect(x: r.minX * e.width, y: r.minY * e.height,
                                                           width: r.width * e.width, height: r.height * e.height))
            else { return nil }
            base = b
        } else if let rollBase {
            base = rollBase
        } else {
            return nil
        }
        let framed = Pipeline.framed(img, recipe)
        let space = InversionSpace.rec2020
        guard let h = Analyzer.densityHistogram(framed, base: base),
              let m = Analyzer.densityMeasurement(framed, base: base),
              let w = Analyzer.densityMeasurement(Pipeline.matrix(framed, space.fromSRGB), base: space.convert(base))
        else { return nil }
        return FrameMeasurement(hist: h, axis: NeutralAxis.fit(cells: m.cells, points: m.points),
                                widePoints: FramePoints(black: w.points.black, white: w.points.white),
                                wideAxis: NeutralAxis.fit(cells: w.cells, points: w.points))
    }

    private func saveRoll() {
        guard !suppressSave, let folder = folderURL else { return }
        var base = rollBase
        let baseVersion = savedRollVersion(rollBase?.decode.rawVersion)
        base?.decode.rawVersion = baseVersion
        let file = RollFile(decode: savedRollDecode, base: base,
                            excluded: rollExcluded.sorted(), analysis: rollAnalysis,
                            reference: referenceName, picked: rollPicked.sorted(),
                            metadata: rollMeta.isEmpty ? nil : rollMeta)
        do {
            try RollStore.save(file, folder: folder)
        } catch {
            errorMessage = "Couldn't save the roll file: \(error.localizedDescription)"
        }
    }

    // MARK: - Shooting data (analog metadata for exports)

    /// Roll-level shooting data, stored in the roll file. Saved debounced (typing).
    var rollMeta = RollMetadata() {
        didSet { if oldValue != rollMeta { scheduleRollSave() } }
    }
    var isRollInfoShown = false
    @ObservationIgnored private var rollSaveTask: Task<Void, Never>?

    private func scheduleRollSave() {
        rollSaveTask?.cancel()
        rollSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            saveRoll()
        }
    }

    // MARK: - Reference frame (C5)

    /// File name of the pinned reference frame (stored in the roll file).
    private(set) var referenceName: String? {
        didSet { if oldValue != referenceName { saveRoll() } }
    }
    /// Show the reference next to the current frame.
    var referenceSideBySide = false
    /// Held R: the reference replaces the current frame in the preview.
    private(set) var showReferenceFlash = false
    /// The reference's positive, rendered once to memory (RGBAh, working space). Re-rendered
    /// only when its recipe, the roll decode, roll base or roll analysis change.
    private(set) var referenceImage: CIImage?
    private(set) var isRenderingReference = false

    /// Linear preview-size decode of the reference (survives recipe edits).
    @ObservationIgnored private var referenceDecode: (url: URL, decode: DecodeSettings, image: CIImage)?
    /// Reference recipe with base + points measured on `referenceDecode`, and its inverted
    /// positive before tone — inputs for Match WB.
    @ObservationIgnored private var referenceMeasured: (recipe: EditRecipe, inverted: CIImage)?
    @ObservationIgnored private var renderedReferenceKey: ReferenceKey?

    var referenceURL: URL? {
        referenceName.flatMap { n in files.first { $0.lastPathComponent == n } }
    }

    var isReferenceFrame: Bool {
        selection != nil && selection?.lastPathComponent == referenceName
    }

    /// Everything the rendered reference depends on; drives `.task(id:)` in the view.
    struct ReferenceKey: Equatable {
        var url: URL
        var decode: DecodeSettings
        var recipe: EditRecipe
        var rollBase: SIMD3<Float>?
        var analysis: RollAnalysis?
        var output: ExportSettings.Format
    }

    var referenceKey: ReferenceKey? {
        guard let url = referenceURL, let r = recipes[url] else { return nil }
        return ReferenceKey(url: url, decode: rollDecode.forFrame(r), recipe: r.rendering,
                            rollBase: rollBaseRGB(for: r),
                            analysis: rollAnalysis(for: r),
                            output: exportSettings.format)
    }

    /// Pin the selected frame as the roll's reference (⇧R).
    func setReference() {
        guard let url = selection else { return }
        guard recipes[url]?.isRenderable == true else {
            errorMessage = "Invert this frame first (sample the film base) or switch it to Positive, then pin it as reference."
            return
        }
        referenceName = url.lastPathComponent
        errorMessage = nil
    }

    func clearReference() {
        referenceName = nil
        referenceSideBySide = false
        showReferenceFlash = false
    }

    /// Render the reference positive if its inputs changed. Decodes only when the frame or the
    /// decode settings changed; a recipe edit just re-renders from the cached decode.
    func renderReference() async {
        guard let key = referenceKey else {
            referenceImage = nil
            referenceMeasured = nil
            renderedReferenceKey = nil
            return
        }
        if key == renderedReferenceKey, referenceImage != nil { return }
        isRenderingReference = true
        defer { isRenderingReference = false }

        let linear: CIImage
        if let d = referenceDecode, d.url == key.url, d.decode == key.decode {
            linear = d.image
        } else if let p = preview, p.url == key.url, !showsAppleDefault {
            linear = p.image                                   // reference is the open frame
        } else {
            let url = key.url, settings = key.decode, edge = Self.previewLongEdge
            let img: CIImage? = await Task.detached(priority: .userInitiated) {
                try? RawDecoder.smallLinearImage(url: url, settings: settings, maxLongEdge: edge)
            }.value
            guard !Task.isCancelled else { return }
            guard let img else {
                errorMessage = "Couldn't decode the reference frame \(key.url.lastPathComponent)."
                return
            }
            linear = img
        }
        referenceDecode = (key.url, key.decode, linear)

        guard let r = Self.measuredInversion(key.recipe, on: linear, rollBase: key.rollBase,
                                             roll: key.analysis) else {
            referenceImage = nil
            referenceMeasured = nil
            return
        }
        let framed = Pipeline.framed(linear, r)
        // No sharpening: the reference flash is for comparing colour and tone, and this decode's
        // scale isn't known here.
        let clean: CIImage? = r.liftsShadows ? await Task.detached(priority: .userInitiated) { [url = key.url] in
            ShadowCleaner.clean(linear, scale: 0, iso: ShadowCleaner.iso(of: url))
        }.value : nil
        guard !Task.isCancelled else { return }
        let positive = Pipeline.positive(framed, r, detailScale: 0, sourceSize: linear.extent.size,
                                         clean: clean.map { Pipeline.framed($0, r) },
                                         output: key.output)
        guard let cg = RenderEngine.previewContext.createCGImage(
            positive, from: positive.extent, format: .RGBAh,
            colorSpace: RenderEngine.workingSpace, deferred: false) else { return }
        guard !Task.isCancelled else { return }
        referenceImage = CIImage(cgImage: cg, options: [.colorSpace: RenderEngine.workingSpace])
        referenceMeasured = (r, Pipeline.inverted(framed, r))
        renderedReferenceKey = key
    }

    /// `r` with its film base and (if auto) density points measured on `image`, a decode of its
    /// own frame — as `refreshInversion` does for the open frame, without side effects.
    /// nil when the frame has no base of its own and no roll base applies.
    nonisolated static func measuredInversion(_ recipe: EditRecipe, on image: CIImage,
                                  rollBase: SIMD3<Float>?, roll: RollAnalysis?) -> EditRecipe? {
        var r = recipe
        if r.isPositive { return r }                 // digital frame: no base, no inversion
        if let src = r.inversion.baseRect {
            let e = image.extent
            let px = CGRect(x: e.minX + src.minX * e.width, y: e.minY + src.minY * e.height,
                            width: src.width * e.width, height: src.height * e.height)
            guard let b = Analyzer.average(image, in: px) else { return nil }
            r.inversion.base = b
        } else if r.inversion.standalone {
            let kept = r.inversion.autoPoints ? nil : r.inversion.base
            guard let b = kept ?? Analyzer.clearestFilm(Pipeline.framed(image, r)) else { return nil }
            r.inversion.base = b
        } else if let rollBase {
            r.inversion.base = rollBase
        } else {
            return nil
        }
        if r.inversion.autoPoints, let base = r.inversion.base,
           let pts = PointResolver.automatic(r.inversion, framed: Pipeline.framed(image, r), base: base,
                                             roll: roll)?.points {
            r.inversion.dBlack = pts.black
            r.inversion.dWhite = pts.white
        }
        return r
    }

    var canMatchReference: Bool {
        referenceMeasured != nil && !isReferenceFrame && open.isRenderable
    }

    /// Set temperature/tint so this frame's midtone grey-world balance matches the reference's.
    /// Compared on the inverted positives before tone (linear), with each frame's own tone gain:
    /// wanted gain g = g_ref · mean_ref / mean_cur, normalised to green (exposure untouched).
    /// Two passes, because the midtone mask depends on the gain.
    func matchWhiteBalanceToReference() {
        guard let ref = referenceMeasured, let decode = currentDecode, recipe.isRenderable else { return }
        guard let refMean = Analyzer.greyWorld(ref.inverted, gain: ref.recipe.tone.gain) else {
            errorMessage = "The reference has too few neutral midtones to match against."
            return
        }
        let cur = Pipeline.inverted(Pipeline.framed(decode.image, recipe), recipe)
        var tone = recipe.tone
        for _ in 0..<2 {
            guard let curMean = Analyzer.greyWorld(cur, gain: tone.gain) else {
                errorMessage = "This frame has too few neutral midtones to match."
                return
            }
            let g = ref.recipe.tone.gain * refMean / curMean
            let a = log2f(g.x / g.y), b = log2f(g.z / g.y)
            guard a.isFinite, b.isFinite else { return }
            tone.temperature = min(max((a - b) / 2, -1), 1)
            tone.tint = min(max((a + b) / 2, -1), 1)
        }
        recipe.tone.temperature = tone.temperature
        recipe.tone.tint = tone.tint
        errorMessage = nil
    }

    // MARK: - Folder

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Roll"
        panel.message = "Choose a folder of RAW files (Nikon NEF, Canon CR2/CR3, Fujifilm RAF)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadFolder(url)
    }

    func loadFolder(_ url: URL) {
        flushSaves()                     // finish writing the previous roll first
        cancelAnalysis()
        rollBaseTask?.cancel()
        histogramCache = [:]
        neutralTrust = [:]
        thumbnails.reset()
        thumbnailTask?.cancel()
        thumbnailDirty = []
        folderURL = url
        tool = .none
        exportStatus = nil
        rollExportFolder = nil
        let items = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        files = items
            .filter { RawDecoder.supportedExtensions.contains($0.pathExtension.lowercased()) || Panorama.isPanorama($0)
                || FrameVersion.isRawVersion($0) }
        originals = Dictionary(uniqueKeysWithValues: files.compactMap { f in FrameVersion.original(of: f).map { (f, $0) } })
        files = FrameVersion.sorted(files, originals: originals)

        panoramaFrames = Self.panoramaFrames(in: files)

        // Load sidecars without immediately re-writing them.
        suppressSave = true
        var loaded: [URL: EditRecipe] = [:]
        var rollSettings: DecodeSettings?
        var rollVersion: String?
        var unversioned = Set<URL>()            // edited before decoder versions were saved
        for f in files {
            if let s = Sidecar.load(for: f) {
                loaded[f] = s.recipe
                if rollSettings == nil { rollSettings = s.decode }
                if rollVersion == nil { rollVersion = s.decode.rawVersion }
                if s.decode.rawVersion == nil || (s.recipe.usesOwnDecode && s.recipe.rawVersion == nil) { unversioned.insert(f) }
            } else if Panorama.isPanorama(f) {
                loaded[f] = Self.switched(EditRecipe(), to: .positive)      // lost its sidecar
            }
        }
        RawVersions.prepare(loaded.filter { $0.value.rawVersion != nil }.map { Panorama.metadataSource($0.key) })
        for (f, r) in loaded where r.rawVersion != nil {
            loaded[f]?.rawVersion = RawVersions.loaded(r.rawVersion, for: Panorama.metadataSource(f))
        }
        recipes = loaded
        let roll = RollStore.load(folder: url)
        var decode = roll?.decode ?? rollSettings ?? DecodeSettings()   // roll file is authoritative
        var base = roll?.base
        if let raw = rollVersionSource {
            // The base was measured with the roll's decoder, also when that wasn't written down.
            let baseVersion = RawVersions.loaded(roll?.base?.decode.rawVersion ?? decode.rawVersion ?? rollVersion, for: raw)
            base?.decode.rawVersion = baseVersion
            decode.rawVersion = RawVersions.loaded(decode.rawVersion ?? rollVersion, for: raw)
        }
        rollBase = base
        rollExcluded = Set(roll?.excluded ?? [])
        rollPicked = Set(roll?.picked ?? [])
        picksOnly = false
        rollAnalysis = roll?.analysis
        referenceName = roll?.reference.flatMap { n in files.contains { $0.lastPathComponent == n } ? n : nil }
        referenceSideBySide = false
        rollMeta = roll?.metadata ?? RollMetadata()
        rollDecode = decode
        suppressSave = false
        recordRawVersions(unversioned, roll: roll != nil && roll?.decode.rawVersion == nil && !loaded.isEmpty)

        selection = files.first
        scheduleThumbnails(Set(files), delay: .zero)
        if files.isEmpty {
            preview = nil
            errorMessage = "No RAW files (NEF, CR2, CR3, RAF) in \(url.lastPathComponent)."
        }
    }

    // MARK: - Decoding

    private func scheduleDecode(debounce: Bool) {
        decodeTask?.cancel()
        generation += 1
        let myGeneration = generation

        guard let url = selection else {
            preview = nil
            isDecoding = false
            return
        }
        let settings = rollDecode.forFrame(recipe)
        let mode: DecodeMode = showsAppleDefault ? .appleDefault : .neutralLinear
        dropFullResIfStale()        // new frame or new decode settings: the full-res copy is invalid

        decodeTask = Task { [decoder] in
            if debounce {
                try? await Task.sleep(for: .milliseconds(120))   // coalesce slider drags
            }
            guard !Task.isCancelled else { return }
            isDecoding = true
            defer { if myGeneration == generation { isDecoding = false } }

            do {
                var result = try await decoder.decode(url: url, settings: settings, mode: mode,
                                                      maxLongEdge: Self.previewLongEdge)
                guard !Task.isCancelled else { return }
                if recipe.liftsShadows, mode == .neutralLinear { result.clean = await result.cleaned() }
                guard !Task.isCancelled else { return }
                preview = result
                ensureCleanShadows()
                errorMessage = nil
                // Base RGB depends on the decode settings: re-measure on every new decode.
                if mode == .neutralLinear { refreshInversion(for: url) }
                // Zoomed in: the full-res copy has to follow the new frame / settings as well.
                if needsFullRes { ensureFullRes(delay: .milliseconds(250)) }
            } catch {
                guard !Task.isCancelled else { return }
                preview = nil
                errorMessage = error.localizedDescription
            }
        }
    }
}


// MARK: - RAW decoder versions (see `RawVersions`)

extension AppModel {
    /// The RAW file that says which decoder versions exist for the roll.
    private var rollVersionSource: URL? {
        (files.first { !Panorama.isPanorama($0) } ?? files.first).map(Panorama.metadataSource)
    }

    private func savedRollVersion(_ version: String?) -> String? {
        rollVersionSource.flatMap { RawVersions.saved(version, for: $0) } ?? version
    }

    /// The roll's decode settings as written to files.
    private var savedRollDecode: DecodeSettings {
        var d = rollDecode
        d.rawVersion = savedRollVersion(d.rawVersion)
        return d
    }

    private func sidecarFile(_ r: EditRecipe, for url: URL) -> SidecarFile {
        var r = r
        if r.usesOwnDecode { r.rawVersion = RawVersions.saved(r.rawVersion, for: Panorama.metadataSource(url)) }
        return SidecarFile(decode: savedRollDecode, recipe: r)
    }

    /// Edits from before NegConv saved the decoder version: write down the current one, which is what
    /// they are shown with now, so that the next macOS update doesn't change them. Quietly: a folder
    /// that can't be written to is no reason for an error message.
    private func recordRawVersions(_ urls: Set<URL>, roll: Bool) {
        guard let folder = folderURL, roll || !urls.isEmpty,
              FileManager.default.isWritableFile(atPath: folder.path) else { return }
        Task {
            await Task.detached(priority: .utility) { RawVersions.prepare(urls.map(Panorama.metadataSource)) }.value
            guard folderURL == folder else { return }
            for url in urls {
                guard let r = recipes[url] else { continue }
                try? Sidecar.save(sidecarFile(r, for: url), for: url)
            }
            if roll { recordRollVersion(folder) }
        }
    }

    /// Only adds the version to the roll file. `saveRoll` would write the roll as it is in memory,
    /// where e.g. a reference frame that is missing from the folder just now is already left out.
    private func recordRollVersion(_ folder: URL) {
        guard var file = RollStore.load(folder: folder) else { return }
        if file.decode.rawVersion == nil { file.decode.rawVersion = savedRollVersion(rollDecode.rawVersion) }
        if file.base != nil, file.base?.decode.rawVersion == nil {
            file.base?.decode.rawVersion = savedRollVersion(rollBase?.decode.rawVersion)
        }
        try? RollStore.save(file, folder: folder)
    }

    /// The decoder version of the open frame, if it isn't the one macOS uses by default.
    var openRawVersion: String? { open.usesOwnDecode ? open.rawVersion : rollDecode.rawVersion }

    /// Decode the open photo, or its roll, with the version macOS uses by default. Undoable with ⌘Z.
    func useCurrentRawVersion(undo: UndoManager? = NSApplication.shared.keyWindow?.undoManager) {
        guard let url = selection else { return }
        if recipe.usesOwnDecode {
            var r = recipe
            r.rawVersion = nil
            replaceRecipe(of: url, with: r, undo: undo, action: "Use Current RAW Decoder")
        } else {
            var decode = rollDecode, analysis = rollAnalysis
            decode.rawVersion = nil
            analysis?.frames = [:]                  // out of date: measured with the other version
            replaceRollDecode(decode, base: rollBase, analysis: analysis, undo: undo)
        }
    }

    private func replaceRollDecode(_ decode: DecodeSettings, base: RollBase?, analysis: RollAnalysis?, undo: UndoManager?) {
        let old = (decode: rollDecode, base: rollBase, analysis: rollAnalysis, folder: folderURL)
        undo?.registerUndo(withTarget: self) { [weak undo] model in
            MainActor.assumeIsolated {
                guard model.folderURL == old.folder else { return }     // another roll was opened since
                model.replaceRollDecode(old.decode, base: old.base, analysis: old.analysis, undo: undo)
            }
        }
        undo?.setActionName("Use Current RAW Decoder")
        histogramCache = [:]
        rollBase = base
        rollAnalysis = analysis
        rollDecode = decode                 // decodes again and re-measures the base if it has to
    }
}

// MARK: - Panoramas

extension AppModel {
    /// Align `urls`, write the `.negpano` file next to them and open it. It starts with the look
    /// of its reference frame (if that is a positive), cropped to the part without empty corners.
    /// Returns the frames that could only be shifted into place.
    func createPanorama(from urls: [URL], progress: @escaping @Sendable (Double) -> Void) async throws -> [String] {
        guard let folder = folderURL else { return [] }
        let build = Task.detached(priority: .userInitiated) { try Panorama.build(urls, progress: progress) }
        let built = try await withTaskCancellationHandler { try await build.value } onCancel: { build.cancel() }
        try Task.checkCancellation()
        guard folderURL == folder else { throw CancellationError() }

        // "…_9803" + "…_9805" → "…_9803-9805"
        let first = urls[0].deletingPathExtension().lastPathComponent
        let last = urls[urls.count - 1].deletingPathExtension().lastPathComponent
        let tail = String(last.reversed().prefix { $0.isNumber }.reversed())
        let name = "\(first)-\(tail.isEmpty ? last : tail)"
        var url = folder.appendingPathComponent(name).appendingPathExtension(Panorama.fileExtension)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) \(n)").appendingPathExtension(Panorama.fileExtension)
            n += 1
        }
        try built.panorama.save(to: url)

        let reference = built.panorama.urls(besides: url)[built.panorama.reference]
        var r = recipes[reference] ?? EditRecipe()
        if !r.isPositive { r = Self.switched(EditRecipe(), to: .positive) }
        r.spots = []            // these are tied to places in the single frame
        r.layers = []
        r.geometry = Geometry(crop: built.crop)
        files = FrameVersion.sorted(files + [url], originals: originals)
        panoramaFrames[url] = built.panorama.frames.map(\.name)
        recipes[url] = r
        tool = .none
        picksOnly = false
        selection = url
        return built.weak
    }

    /// Another version of a photo or panorama (nil = the selected one), to edit differently. It
    /// starts with the edits of the one it is made from and is opened.
    func newVersion(of url: URL? = nil) {
        guard let source = url ?? selection, files.contains(source) else { return }
        let new: URL
        do {
            new = try FrameVersion.create(from: source, original: originals[source])
        } catch {
            errorMessage = "Couldn't make a new version of \(source.lastPathComponent): \(error.localizedDescription)"
            return
        }
        originals[new] = originals[source] ?? source.lastPathComponent
        if let frames = panoramaFrames[source] { panoramaFrames[new] = frames }
        files = FrameVersion.sorted(files + [new], originals: originals)
        if let r = recipes[source] { recipes[new] = r }
        scheduleThumbnails([new])
        tool = .none
        selection = new
    }

    /// Move a panorama or a version (its file and its edits, never a RAW file) to the Trash.
    func trashVirtual(_ url: URL) {
        guard Panorama.isPanorama(url) || FrameVersion.isRawVersion(url), files.contains(url) else { return }
        flushSaves()
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            errorMessage = "Couldn't move \(url.lastPathComponent) to the Trash: \(error.localizedDescription)"
            return
        }
        try? FileManager.default.trashItem(at: Sidecar.url(for: url), resultingItemURL: nil)
        removeFromRoll([url])
        if isPicked(url) { togglePicked(url) }
    }

    /// Forget frames whose files were moved out of the folder. The roll file keeps their "excluded
    /// from analysis" marks, in case they are put back.
    func removeFromRoll(_ gone: Set<URL>) {
        guard !gone.isEmpty else { return }
        if let s = selection, gone.contains(s) {
            let i = files.firstIndex(of: s) ?? 0
            tool = .none
            selection = files[i...].first { !gone.contains($0) } ?? files[..<i].last { !gone.contains($0) }
        }
        files.removeAll { gone.contains($0) }
        recipes = recipes.filter { !gone.contains($0.key) }
        panoramaFrames = panoramaFrames.filter { !gone.contains($0.key) }
        originals = originals.filter { !gone.contains($0.key) }
        let names = Set(gone.map(\.lastPathComponent))
        if let r = referenceName, names.contains(r) { clearReference() }
        // The roll's points stay as measured. Only the frames' own entries go, or the analysis would
        // read "out of date" and re-analysing would change the look of the frames that stay.
        if var a = rollAnalysis, a.frames.keys.contains(where: names.contains) {
            a.frames = a.frames.filter { !names.contains($0.key) }
            a.framePoints = a.framePoints?.filter { !names.contains($0.key) }
            rollAnalysis = a
        }
    }

    nonisolated static func panoramaFrames(in files: [URL]) -> [URL: [String]] {
        Dictionary(uniqueKeysWithValues: files.filter(Panorama.isPanorama).map { url in
            (url, (try? Panorama.load(url))?.frames.map(\.name) ?? [])
        })
    }
}

// MARK: - Neutralise film base in the RAW decode

extension AppModel {
    /// Frame + sample rect (source-normalised, y-up) used to neutralise: this frame's own base
    /// sample, else the roll base on its frame.
    var baseSampleSource: (url: URL, rect: CGRect)? {
        if let sel = selection, !open.inversion.standalone,
           let r = open.inversion.baseRect { return (sel, r) }
        if let rb = rollBase, let folder = folderURL {
            return (folder.appendingPathComponent(rb.frame), rb.rect)
        }
        return nil
    }

    /// Set the roll's RAW-decode temperature/tint so the film base decodes neutral grey.
    ///
    /// Why: Apple's decoder applies white balance BEFORE its camera → RGB matrix. With the
    /// orange mask left in, the matrix builds the blue channel largely by subtracting the big
    /// red/green signals — in dense areas blue becomes a small difference of large noisy
    /// numbers (noise, speckles, values near 0). With the base already grey at the sensor-WB
    /// stage, the matrix mixes balanced signals and blue keeps its own SNR. The inversion still
    /// divides by the base afterwards, so this changes noise, not the colour maths.
    func neutraliseBase() {
        guard !isNeutralising else { return }
        guard let src = baseSampleSource else {
            errorMessage = "Sample the film base first (Sample Base) — Neutralise uses that area."
            return
        }
        isNeutralising = true
        let start = rollDecode
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Self.solveNeutralDecode(url: src.url, rect: src.rect, start: start)
            }.value
            isNeutralising = false
            guard let result else {
                errorMessage = "Couldn't neutralise the base — is the sample area on clear film base?"
                return
            }
            errorMessage = nil
            rollDecode = result
        }
    }

    /// Newton iteration on (mired, tint) with a finite-difference Jacobian, on small decodes.
    /// Error: (ln B − ln R, ln G − mean(ln R, ln B)) of the sampled base → (0, 0).
    nonisolated static func solveNeutralDecode(url: URL, rect: CGRect,
                                               start: DecodeSettings) -> DecodeSettings? {
        func settings(_ mired: Double, _ tint: Double) -> DecodeSettings {
            var s = start
            s.temperature = Float(1e6 / min(max(mired, 100), 500))     // 10000…2000 K (slider range)
            s.tint = Float(min(max(tint, -150), 150))
            return s
        }
        func measure(_ s: DecodeSettings) -> SIMD3<Float>? {
            guard let img = try? RawDecoder.smallLinearImage(url: url, settings: s, maxLongEdge: 900)
            else { return nil }
            let e = img.extent
            return Analyzer.average(img, in: CGRect(x: e.minX + rect.minX * e.width,
                                                    y: e.minY + rect.minY * e.height,
                                                    width: rect.width * e.width,
                                                    height: rect.height * e.height))
        }
        func err(_ v: SIMD3<Float>) -> SIMD2<Double> {
            let r = log(Double(v.x)), g = log(Double(v.y)), b = log(Double(v.z))
            return SIMD2(b - r, g - (r + b) / 2)
        }
        var mired = 1e6 / Double(start.temperature)
        var tint = Double(start.tint)
        for _ in 0..<6 {
            guard let v0 = measure(settings(mired, tint)) else { return nil }
            let e0 = err(v0)
            if abs(e0.x) < 0.01, abs(e0.y) < 0.01 { break }
            let dm = 10.0, dt = 5.0
            guard let v1 = measure(settings(mired + dm, tint)),
                  let v2 = measure(settings(mired, tint + dt)) else { return nil }
            let e1 = err(v1), e2 = err(v2)
            let j11 = (e1.x - e0.x) / dm, j21 = (e1.y - e0.y) / dm
            let j12 = (e2.x - e0.x) / dt, j22 = (e2.y - e0.y) / dt
            let det = j11 * j22 - j12 * j21
            guard abs(det) > 1e-12 else { return nil }
            let stepM = -(j22 * e0.x - j12 * e0.y) / det
            let stepT = -(-j21 * e0.x + j11 * e0.y) / det
            mired = min(max(mired + max(-150, min(150, stepM)), 100), 500)
            tint = min(max(tint + max(-60, min(60, stepT)), -150), 150)
        }
        return settings(mired, tint)
    }
}


// MARK: - Auto levels

extension AppModel {
    /// Set the RGB master black/white so the picture spans the full range: darkest channel just
    /// at black, brightest channel just below clipping (0.05 % each end). Midtone is kept.
    /// Measured on the preview after inversion, exposure/WB, paper and per-channel levels —
    /// exactly the input of the master levels.
    func autoMasterLevels(black: Bool = true, white: Bool = true) {
        guard let decode = preview, decode.url == selection, recipe.isRenderable else { return }
        var r = recipe
        r.tone.levels.master = ChannelLevels()
        let framed = Pipeline.framed(decode.image, r)
        let colours = Pipeline.blackWhiteColours(framed, r, sourceSize: decode.image.extent.size)
        let linear = Pipeline.blackWhite(Pipeline.inverted(framed, r), r, colours: colours)
        let clean = r.liftsShadows
            ? decode.clean.map { Pipeline.blackWhite(Pipeline.framed($0, r), r, colours: colours) } ?? linear : nil
        r = r.afterBlackWhite
        let toned = Pipeline.toned(linear, r.tone, r.paper, wide: r.isWide, clean: clean)
        guard let pts = Analyzer.autoLevels(toned) else { return }
        // Endpoints are measured in the master's INPUT space, so each is independent of the other.
        if black { recipe.tone.levels.master.black = min(max(pts.black, -0.2), 0.6) }
        if white { recipe.tone.levels.master.white = min(max(pts.white, 0.4), 1.5) }
    }
}
