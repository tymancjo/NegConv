import AppKit
import Observation
import SwiftUI

// Import Rolls — window model. Logic lives in Import.swift / ImportCopy.swift.

/// What the user sets for one roll before import. Keyed by the roll's first source file.
struct RollDraft: Equatable {
    var camera: String
    var film: String
    /// nil = previous roll + 1 (first roll: `RollCounter.next`).
    var rollOverride: Int?
    /// Scan date, used in the names.
    var date: Date
    /// Written to `NegConv Roll.json`.
    var meta: RollMetadata
}

/// Cancel flag and byte counter shared with the background copy.
final class ImportRunControl: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false
    private var _bytes: Int64 = 0

    var cancelled: Bool { lock.withLock { _cancelled } }
    var bytes: Int64 { lock.withLock { _bytes } }
    func cancel() { lock.withLock { _cancelled = true } }
    func add(_ n: Int64) { lock.withLock { _bytes += n } }
}

@MainActor
@Observable
final class ImportModel {
    private(set) var source: URL?
    private(set) var destination: URL?
    private(set) var plan = ImportPlan(files: [])
    private(set) var drafts: [URL: RollDraft] = [:]
    /// Source file → roll folder it was already imported into.
    private(set) var duplicates: [URL: String] = [:]
    var selectedFile: URL?
    /// Key (first file) of the roll shown in the side panel.
    var selectedRoll: URL?
    private(set) var isScanning = false
    private(set) var isImporting = false
    private(set) var copiedBytes: Int64 = 0
    private(set) var totalBytes: Int64 = 0
    private(set) var status: String?
    private(set) var results: [RollImportResult] = []
    let thumbnails = ThumbnailStore()

    @ObservationIgnored private var control: ImportRunControl?
    @ObservationIgnored private var aliases = CameraAliases.load()
    private var firstRollNumber = 1

    private enum Keys {
        static let destination = "importDestinationPath"
        static let lastSource = "importLastSourcePath"
        static let lastCamera = "importLastCameraCode"
        static let lastFilm = "importLastFilmCode"
        // Shared with Retag: last photographer / copyright.
        static let photographer = "retagPhotographer"
        static let copyright = "retagCopyright"
    }

    init() {
        if let p = UserDefaults.standard.string(forKey: Keys.destination) {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue {
                destination = URL(fileURLWithPath: p, isDirectory: true)
            }
        }
        firstRollNumber = RollCounter.next(in: destination)
    }

    // MARK: Source & destination

    func chooseSource() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the card (or its DCIM folder) with the scan RAW files"
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path, forKey: Keys.lastSource)
        load(url)
    }

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder that holds your roll folders"
        panel.directoryURL = destination
        guard panel.runModal() == .OK, let url = panel.url else { return }
        destination = url
        UserDefaults.standard.set(url.path, forKey: Keys.destination)
        firstRollNumber = RollCounter.next(in: url)
        markDuplicates()
    }

    func load(_ url: URL) {
        source = url
        plan = ImportPlan(files: [])
        drafts = [:]
        duplicates = [:]
        results = []
        status = nil
        selectedFile = nil
        selectedRoll = nil
        thumbnails.reset()
        isScanning = true
        Task {
            let files = await Task.detached(priority: .userInitiated) { ImportScanner.scan(url) }.value
            guard source == url else { return }
            plan = ImportPlan(files: files)
            isScanning = false
            firstRollNumber = RollCounter.next(in: destination)
            markDuplicates()
            rebuildDrafts()
            selectedFile = files.first?.url
            selectedRoll = keys.first
            status = files.isEmpty ? "No RAW files (NEF, CR2, CR3, RAF) found." : nil
            for f in files { thumbnails.request(f.url, .embedded) }
        }
    }

    /// Files already imported into a roll folder under the destination are skipped.
    private func markDuplicates() {
        guard let destination else { duplicates = [:]; return }
        let index = ImportIndex.build(root: destination)
        var d: [URL: String] = [:]
        for f in plan.files { if let folder = index[ImportFingerprint(f)] { d[f.url] = folder } }
        duplicates = d
        plan.skipped.formUnion(d.keys)
    }

    // MARK: Rolls

    var keys: [URL] { plan.groups.map { plan.key(of: $0) } }

    func group(of url: URL) -> Range<Int>? {
        guard let i = plan.files.firstIndex(where: { $0.url == url }) else { return nil }
        return plan.groups.first { $0.contains(i) }
    }

    /// Frame number this file will get (nil when skipped).
    func frameNumber(of url: URL) -> Int? {
        guard let g = group(of: url) else { return nil }
        return plan.included(g).firstIndex { $0.url == url }.map { $0 + 1 }
    }

    func rollNumber(_ key: URL) -> Int {
        var n = firstRollNumber - 1
        for k in keys {
            n = drafts[k]?.rollOverride ?? n + 1
            if k == key { return n }
        }
        return n
    }

    func rollName(_ key: URL) -> RollName? {
        guard let d = drafts[key] else { return nil }
        return RollName(date: d.date, camera: d.camera, film: d.film, roll: rollNumber(key))
    }

    func splitBefore(_ url: URL) {
        guard let i = plan.files.firstIndex(where: { $0.url == url }) else { return }
        plan.splitBefore(i)
        rebuildDrafts()
        selectedRoll = url
    }

    func mergeWithPrevious(_ key: URL) {
        guard let i = plan.files.firstIndex(where: { $0.url == key }) else { return }
        plan.mergeWithPrevious(rollStartingAt: i)
        rebuildDrafts()
        if selectedRoll == key, let g = group(of: key) { selectedRoll = plan.key(of: g) }
    }

    func toggleSkip(_ url: URL) {
        plan.toggleSkip(url)
    }

    func splitByGaps(minutes: Double) {
        plan.splitByGaps(minutes * 60)
        rebuildDrafts()
    }

    func resetRolls() {
        plan.reset()
        plan.skipped.formUnion(duplicates.keys)
        rebuildDrafts()
        selectedRoll = keys.first
    }

    /// One draft per roll: existing ones kept, new rolls copy the previous roll's codes and data.
    private func rebuildDrafts() {
        var new: [URL: RollDraft] = [:]
        var prev: RollDraft?
        for g in plan.groups {
            let k = plan.key(of: g)
            if let d = drafts[k] { new[k] = d; prev = d; continue }
            var d = prev ?? defaultDraft()
            d.rollOverride = nil
            d.date = Calendar.current.startOfDay(for: plan.files[g.lowerBound].captureTime)
            new[k] = d
            prev = d
        }
        drafts = new
        if let s = selectedRoll, new[s] == nil { selectedRoll = keys.first }
    }

    private func defaultDraft() -> RollDraft {
        let ud = UserDefaults.standard
        var d = RollDraft(camera: ud.string(forKey: Keys.lastCamera) ?? "",
                          film: ud.string(forKey: Keys.lastFilm) ?? "",
                          rollOverride: nil, date: Date(), meta: RollMetadata())
        d.meta.photographer = ud.string(forKey: Keys.photographer) ?? ""
        d.meta.copyright = ud.string(forKey: Keys.copyright) ?? ""
        applyCamera(&d)
        applyFilm(&d)
        return d
    }

    private func applyCamera(_ d: inout RollDraft) {
        if let a = aliases[d.camera] {
            d.meta.cameraMake = a.make
            d.meta.cameraModel = a.model
        }
    }

    private func applyFilm(_ d: inout RollDraft) {
        guard !d.film.isEmpty else { return }
        let f = FilmNames.parse(d.film)
        d.meta.filmStock = f.stock
        if let iso = f.iso { d.meta.boxISO = iso }
    }

    func draftBinding(_ key: URL) -> Binding<RollDraft> {
        Binding(get: { [weak self] in
                    self?.drafts[key] ?? RollDraft(camera: "", film: "", rollOverride: nil,
                                                   date: Date(), meta: RollMetadata())
                },
                set: { [weak self] in self?.setDraft($0, key) })
    }

    func rollNumberBinding(_ key: URL) -> Binding<Int> {
        Binding(get: { [weak self] in self?.rollNumber(key) ?? 0 },
                set: { [weak self] v in self?.drafts[key]?.rollOverride = max(0, v) })
    }

    private func setDraft(_ value: RollDraft, _ key: URL) {
        guard let old = drafts[key] else { return }
        var d = value
        if d.camera != old.camera { applyCamera(&d) }
        if d.film != old.film { applyFilm(&d) }
        // Make / model edited for a known code → remember it (shared with Retag).
        if d.camera == old.camera, RollName.isValidCode(d.camera),
           d.meta.cameraMake != old.meta.cameraMake || d.meta.cameraModel != old.meta.cameraModel {
            aliases[d.camera] = CameraAlias(make: d.meta.cameraMake, model: d.meta.cameraModel)
            CameraAliases.save(aliases)
        }
        drafts[key] = d
    }

    // MARK: Import

    var requests: [RollImportRequest] {
        plan.groups.compactMap { g in
            let k = plan.key(of: g)
            let files = plan.included(g)
            guard !files.isEmpty, let name = rollName(k), let d = drafts[k] else { return nil }
            return RollImportRequest(name: name, files: files, metadata: d.meta)
        }
    }

    var problems: [String] {
        guard source != nil, !plan.files.isEmpty else { return [] }
        guard let destination else { return ["Choose a destination folder"] }
        return RollImporter.preflight(requests, root: destination)
    }

    var progress: Double { totalBytes > 0 ? Double(copiedBytes) / Double(totalBytes) : 0 }

    func startImport() {
        guard let destination, let source, !isImporting else { return }
        let reqs = requests
        guard !reqs.isEmpty, RollImporter.preflight(reqs, root: destination).isEmpty else { return }

        if let first = reqs.first {
            let ud = UserDefaults.standard
            ud.set(first.name.camera, forKey: Keys.lastCamera)
            ud.set(first.name.film, forKey: Keys.lastFilm)
            ud.set(first.metadata.photographer, forKey: Keys.photographer)
            ud.set(first.metadata.copyright, forKey: Keys.copyright)
        }

        let control = ImportRunControl()
        self.control = control
        isImporting = true
        results = []
        copiedBytes = 0
        totalBytes = reqs.flatMap(\.files).reduce(Int64(0)) { $0 + $1.bytes }

        let poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                self?.copiedBytes = control.bytes
            }
        }

        Task {
            for (n, r) in reqs.enumerated() {
                if control.cancelled { break }
                status = "Roll \(n + 1) of \(reqs.count): \(r.name.folderName)"
                let result: Result<RollImportResult, Error> = await Task.detached(priority: .userInitiated) {
                    Result {
                        try RollImporter.run(r, root: destination, sourceRoot: source,
                                             isCancelled: { control.cancelled },
                                             progress: { control.add($0) })
                    }
                }.value
                switch result {
                case .success(let res): results.append(res)
                case .failure(let e):
                    var res = RollImportResult(folder: destination.appendingPathComponent(r.name.folderName))
                    res.failures = [("", e.localizedDescription)]
                    results.append(res)
                }
            }
            poll.cancel()
            copiedBytes = control.bytes
            isImporting = false
            self.control = nil
            status = summary(cancelled: control.cancelled)
            firstRollNumber = RollCounter.next(in: destination)
            markDuplicates()                       // copied frames are now "already imported"
        }
    }

    func cancelImport() { control?.cancel() }

    private func summary(cancelled: Bool) -> String {
        let frames = results.reduce(0) { $0 + $1.copied.count }
        let failed = results.reduce(0) { $0 + $1.failures.count }
        let gb = String(format: "%.2f GB", Double(copiedBytes) / 1e9)
        var s = "Imported \(frames) frame\(frames == 1 ? "" : "s") into \(results.filter { !$0.copied.isEmpty }.count) roll folder(s) · \(gb) · verified"
        if failed > 0 { s += " · \(failed) failed" }
        if cancelled { s += " · cancelled" }
        return s
    }

    /// First roll folder that received frames.
    var importedFolder: URL? { results.first { !$0.copied.isEmpty }?.folder }

    func revealImported() {
        let folders = results.filter { !$0.copied.isEmpty }.map(\.folder)
        if !folders.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(folders) }
    }

    // MARK: Card

    private var sourceVolume: URL? {
        guard let source,
              let v = try? source.resourceValues(forKeys: [.volumeURLKey, .volumeIsEjectableKey,
                                                           .volumeIsRemovableKey]),
              v.volumeIsEjectable == true || v.volumeIsRemovable == true else { return nil }
        return v.volume
    }

    var canEject: Bool { !isImporting && sourceVolume != nil }

    func ejectCard() {
        guard let volume = sourceVolume else { return }
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: volume)
            let name = volume.lastPathComponent
            source = nil
            plan = ImportPlan(files: [])
            drafts = [:]
            thumbnails.reset()
            status = "Ejected \(name)."
        } catch {
            status = "Couldn't eject: \(error.localizedDescription)"
        }
    }
}
