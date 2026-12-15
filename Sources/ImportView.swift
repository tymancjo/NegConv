import SwiftUI

enum ImportWindow {
    static let id = "import"
    static let title = "Import Rolls"
}

struct ImportMenuButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Import Rolls from Card…") { openWindow(id: ImportWindow.id) }
            .keyboardShortcut("i", modifiers: [.command, .shift])
    }
}

/// Copies scan RAWs from a card into one folder per roll (`date_camera_film_roll`), renamed
/// `…_NN`, verified by checksum, with `NegConv Roll.json` prefilled. The card is never changed.
/// Grid: N = new roll starts here, X / space = skip, ←/→ move.
struct ImportView: View {
    @State private var model = ImportModel()
    @Environment(AppModel.self) private var app
    @Environment(\.dismissWindow) private var dismissWindow
    @AppStorage("importTileSize") private var tileSize: Double = 150
    @State private var gapMinutes: Double = 3

    var body: some View {
        HSplitView {
            ImportGrid(model: model, tileSize: tileSize)
                .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
            ImportRollPanel(model: model)
                .frame(minWidth: 320, idealWidth: 360, maxWidth: 480, maxHeight: .infinity)
        }
        .navigationSubtitle(subtitle)
        .toolbar { toolbar }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
    }

    private var subtitle: String {
        [model.source?.path, model.destination.map { "→ " + $0.path }]
            .compactMap { $0 }.joined(separator: "  ")
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button { model.chooseSource() } label: { Label("Card", systemImage: "sdcard") }
                .help("Choose the card or folder with the scan RAW files")
                .disabled(model.isImporting)
            Button { model.chooseDestination() } label: { Label("Destination", systemImage: "folder") }
                .help(model.destination.map { "Roll folders go into \($0.path)" } ?? "Choose where roll folders are created")
                .disabled(model.isImporting)
            Menu {
                ForEach([1.0, 2, 3, 5, 10], id: \.self) { m in
                    Button("Split by Gaps over \(Int(m)) min") { model.splitByGaps(minutes: m) }
                }
                Divider()
                Button("Back to One Roll") { model.resetRolls() }
            } label: {
                Label("Rolls", systemImage: "rectangle.split.3x1")
            }
            .help("Optional: propose new rolls where scanning paused (roll change). Mark rolls by hand with N.")
            .disabled(model.isImporting || model.plan.files.isEmpty)
            Slider(value: $tileSize, in: 90...260)
                .frame(width: 110)
                .help("Thumbnail size")
        }
    }

    private var bottomBar: some View {
        let problems = model.problems
        let reqs = model.requests
        let frames = reqs.reduce(0) { $0 + $1.files.count }
        return VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                if model.isImporting {
                    ProgressView(value: model.progress).frame(width: 160)
                    Text(model.status ?? "").font(.callout).lineLimit(1).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { model.cancelImport() }
                        .keyboardShortcut(.cancelAction)
                } else {
                    if let p = problems.first {
                        Label(problems.count > 1 ? "\(p) (+\(problems.count - 1) more)" : p,
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.callout).foregroundStyle(.orange).lineLimit(2)
                            .help(problems.joined(separator: "\n"))
                    } else if let s = model.status {
                        Text(s).font(.callout).lineLimit(2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let folder = model.importedFolder {
                        Button("Show in Finder") { model.revealImported() }
                        Button("Open Roll") {
                            app.loadFolder(folder)
                            dismissWindow(id: ImportWindow.id)
                        }
                        .help(folder.lastPathComponent)
                    }
                    if model.canEject {
                        Button("Eject Card") { model.ejectCard() }
                    }
                    Button(frames == 0 ? "Import"
                           : "Import \(frames) Frame\(frames == 1 ? "" : "s") · \(reqs.count) Roll\(reqs.count == 1 ? "" : "s")") {
                        model.startImport()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(frames == 0 || !problems.isEmpty)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .background(.bar)
    }
}

// MARK: - Grid

private struct ImportGrid: View {
    @Bindable var model: ImportModel
    let tileSize: Double
    @FocusState private var focused: Bool

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Snapshot the plan once per body pass. SwiftUI can re-run a ForEach child with its
                // old element after the model changed (eject / new card empties `plan.files`), so
                // the closures must never index into the live `model.plan` with a stale range.
                let plan = model.plan
                LazyVStack(alignment: .leading, spacing: 14, pinnedViews: [.sectionHeaders]) {
                    ForEach(rollSections(plan)) { section in
                        Section {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: tileSize, maximum: tileSize * 1.4),
                                                         spacing: 8)], spacing: 8) {
                                ForEach(section.tiles, id: \.file.url) { t in
                                    tile(t.file, index: t.index, group: section.range).id(t.file.url)
                                }
                            }
                            .padding(.horizontal, 12)
                        } header: {
                            header(section, plan: plan)
                        }
                    }
                }
                .padding(.bottom, 12)
            }
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(characters: CharacterSet(charactersIn: "nNxX "), phases: .down) { press in
                guard !model.isImporting, let url = model.selectedFile else { return .ignored }
                if press.characters.lowercased() == "n" { model.splitBefore(url) } else { model.toggleSkip(url) }
                return .handled
            }
            .onKeyPress(.leftArrow) { move(-1, proxy); return .handled }
            .onKeyPress(.rightArrow) { move(1, proxy); return .handled }
            .overlay { emptyState }
            .onAppear { focused = true }
        }
    }

    private func move(_ step: Int, _ proxy: ScrollViewProxy) {
        let files = model.plan.files
        guard !files.isEmpty else { return }
        let i = files.firstIndex { $0.url == model.selectedFile } ?? 0
        let url = files[min(max(i + step, 0), files.count - 1)].url
        select(url)
        proxy.scrollTo(url)
    }

    private func select(_ url: URL) {
        model.selectedFile = url
        if let g = model.group(of: url) { model.selectedRoll = model.plan.key(of: g) }
        focused = true
    }

    @ViewBuilder private var emptyState: some View {
        if model.source == nil {
            ContentUnavailableView {
                Label("No Card", systemImage: "sdcard")
            } description: {
                Text("Choose the card (or its DCIM folder) with the scan RAW files. Nothing on the card is changed.")
            } actions: {
                Button("Choose Card…") { model.chooseSource() }
                if model.destination == nil {
                    Button("Choose Destination…") { model.chooseDestination() }
                }
            }
        } else if model.isScanning {
            ProgressView("Reading card…")
        }
    }

    /// One roll as the grid shows it: the files are copied out of the plan, not indexed later.
    private struct RollSection: Identifiable {
        let number: Int
        let range: Range<Int>
        let key: URL
        let tiles: [(index: Int, file: ImportSource)]
        var id: URL { key }
    }

    private func rollSections(_ plan: ImportPlan) -> [RollSection] {
        plan.groups.enumerated().compactMap { gi, g in
            guard !g.isEmpty, g.upperBound <= plan.files.count else { return nil }
            return RollSection(number: gi, range: g, key: plan.files[g.lowerBound].url,
                               tiles: g.map { ($0, plan.files[$0]) })
        }
    }

    private func header(_ section: RollSection, plan: ImportPlan) -> some View {
        let g = section.range, number = section.number, key = section.key
        let included = section.tiles.map(\.file).filter { !plan.skipped.contains($0.url) }
        let skipped = g.count - included.count
        let bytes = included.reduce(Int64(0)) { $0 + $1.bytes }
        let name = model.rollName(key)
        let invalid = !(name?.problems.isEmpty ?? false)
        let selected = model.selectedRoll == key
        return HStack(spacing: 10) {
            Image(systemName: "film").foregroundStyle(selected ? Color.accentColor : .secondary)
            Text(name?.folderName ?? "Roll \(number + 1)")
                .font(.headline).monospaced()
                .foregroundStyle(invalid ? .orange : .primary)
            Text("\(included.count) frame\(included.count == 1 ? "" : "s")"
                 + (skipped > 0 ? " · \(skipped) skipped" : "")
                 + String(format: " · %.2f GB", Double(bytes) / 1e9))
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
            if number > 0 {
                Button("Merge with Previous") { model.mergeWithPrevious(key) }
                    .controlSize(.small)
                    .disabled(model.isImporting)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.bar)
        .contentShape(Rectangle())
        .onTapGesture { model.selectedRoll = key; focused = true }
    }

    private func tile(_ f: ImportSource, index: Int, group: Range<Int>) -> some View {
        let skipped = model.plan.skipped.contains(f.url)
        let selected = model.selectedFile == f.url
        let frame = model.frameNumber(of: f.url)
        let duplicate = model.duplicates[f.url]
        return VStack(spacing: 3) {
            ThumbnailImage(image: model.thumbnails.images[f.url])
                .frame(height: tileSize * 0.68)
                .opacity(skipped ? 0.3 : 1)
                .overlay(alignment: .topTrailing) {
                    if skipped {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white, .red).padding(3)
                    }
                }
            HStack(spacing: 4) {
                Text(frame.map { String(format: "%02d", $0) } ?? "—")
                    .font(.caption.monospacedDigit().bold())
                Text(f.originalName).font(.caption).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }
            if let duplicate {
                Text("in \(duplicate)").font(.caption2).foregroundStyle(.orange)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(4)
        .background(selected ? Color.accentColor.opacity(0.25) : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .leading) {
            if index == group.lowerBound, index > 0 {
                Rectangle().fill(Color.accentColor).frame(width: 3).padding(.vertical, 4)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { select(f.url) }
        .help("\(f.originalName) · \(f.captureTime.formatted(date: .abbreviated, time: .standard))"
              + (f.hasExifTime ? "" : " (file date)")
              + (duplicate.map { "\nAlready imported into \($0)" } ?? ""))
        .contextMenu {
            Button("New Roll Starts Here (N)") { model.splitBefore(f.url) }
                .disabled(index == group.lowerBound)
            Button(skipped ? "Include (X)" : "Skip (X)") { model.toggleSkip(f.url) }
            if index == group.lowerBound, index > 0 {
                Button("Merge with Previous Roll") { model.mergeWithPrevious(f.url) }
            }
            Divider()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([f.url]) }
        }
        .disabled(model.isImporting)
    }
}

// MARK: - Roll panel

private struct ImportRollPanel: View {
    @Bindable var model: ImportModel

    var body: some View {
        if let key = model.selectedRoll, model.drafts[key] != nil, let g = model.group(of: key) {
            let d = model.draftBinding(key)
            let name = model.rollName(key)
            let included = model.plan.included(g)
            Form {
                Section {
                    TextField("Camera code", text: d.camera, prompt: Text("FEa, FEb, M645"))
                    TextField("Film code", text: d.film, prompt: Text("Portra160, HP5"))
                    TextField("Roll #", value: model.rollNumberBinding(key), format: .number.grouping(.never))
                    DatePicker("Scan date", selection: d.date, displayedComponents: .date)
                } header: {
                    Text("Roll name")
                } footer: {
                    VStack(alignment: .leading, spacing: 3) {
                        if let name {
                            Text(name.folderName + "/").monospaced()
                            if let first = included.first, let last = included.last {
                                Text(name.fileName(frame: 1, frameCount: included.count, ext: first.ext)).monospaced()
                                if included.count > 1 {
                                    Text("… " + name.fileName(frame: included.count, frameCount: included.count,
                                                              ext: last.ext)).monospaced()
                                }
                            }
                            ForEach(name.problems, id: \.self) { p in
                                Text(p).foregroundStyle(.orange)
                            }
                        }
                        Text("Following rolls continue the numbering unless you set their number.")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                }
                RollMetadataSections(meta: d.meta)
            }
            .formStyle(.grouped)
            .disabled(model.isImporting)
        } else {
            Text(model.plan.files.isEmpty ? "" : "Choose a roll")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
