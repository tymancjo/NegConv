import SwiftUI

/// Clean Up Roll: what stays, what goes, and the last chance to rescue a frame with P.
/// The groups are made once, when the sheet opens, so a rescued frame changes its mark but doesn't
/// jump away from under the cursor.
struct CleanUpSheet: View {
    @Environment(AppModel.self) private var model
    @State private var groups: [Group] = []
    @State private var sizes: [URL: Int64] = [:]
    // Not remembered on purpose: every clean-up starts with the folder.
    @State private var destination = CleanUpMover.Destination.rejectedFolder
    @State private var outcome: CleanUpMover.Outcome?

    private struct Group: Identifiable {
        let id: String
        let note: String?
        let urls: [URL]
        var isStaying = false
    }

    var body: some View {
        let plan = model.cleanUpPlan
        VStack(alignment: .leading, spacing: 12) {
            Text("Clean Up Roll").font(.headline)
            if let outcome {
                result(outcome)
            } else {
                Text("Frames you didn't pick move out of the roll folder together with their edits. Click a frame and press **P** to rescue it. The RAW frames of a picked panorama and the other versions of a picked photo stay automatically.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                tiles(plan)
                warnings(plan)
                footer(plan)
            }
        }
        .padding(20)
        .frame(width: 860)
        .interactiveDismissDisabled(model.isCleaningUp)
        .task {
            guard groups.isEmpty else { return }
            groups = makeGroups(plan)
            model.cleanUpOrder = groups.flatMap(\.urls)
            model.cleanUpSelection = model.cleanUpOrder.first
            sizes = await model.cleanUpSizes()
        }
    }

    // MARK: Groups

    private func makeGroups(_ plan: CleanUpPlan) -> [Group] {
        let going = Set(plan.goes)
        let panoramas = plan.goes.filter(Panorama.isPanorama)
        let parts = Set(panoramas.flatMap { model.panoramaFrames[$0] ?? [] })
        var left = plan.goes
        func take(_ match: (URL) -> Bool) -> [URL] {
            let taken = left.filter(match)
            left.removeAll(where: match)
            return taken
        }
        return [
            Group(id: "Panoramas you didn't pick", note: "With the RAW frames they were made from.",
                  urls: take { Panorama.isPanorama($0) || parts.contains($0.lastPathComponent) }),
            Group(id: "Edited, but not picked", note: "You worked on these. Forgot to pick one?",
                  urls: take(model.isEdited)),
            Group(id: "Not picked", note: nil, urls: left),
            Group(id: "Staying", note: nil, urls: model.files.filter { !going.contains($0) }, isStaying: true)
        ].filter { !$0.urls.isEmpty }
    }

    private func tiles(_ plan: CleanUpPlan) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                    ForEach(groups) { group in
                        Section {
                            ForEach(group.urls, id: \.self) { url in
                                CleanUpTile(url: url, keep: plan.stays[url]).id(url)
                            }
                        } header: {
                            header(group, plan)
                        }
                    }
                }
                .padding(2)
            }
            .onChange(of: model.cleanUpSelection) { _, url in
                if let url { proxy.scrollTo(url) }
            }
        }
        .frame(height: 440)
        .disabled(model.isCleaningUp)
    }

    private func header(_ group: Group, _ plan: CleanUpPlan) -> some View {
        let staying = group.urls.filter { plan.stays[$0] != nil }.count
        let changed = group.isStaying ? group.urls.count - staying : staying
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(group.id) · \(group.urls.count)").font(.subheadline.weight(.semibold))
            if changed > 0 {
                Text(group.isStaying ? "\(changed) now going" : "\(changed) rescued")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let note = group.note {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.top, 6)
    }

    // MARK: Warnings

    @ViewBuilder private func warnings(_ plan: CleanUpPlan) -> some View {
        if !plan.unreadable.isEmpty {
            warning("\(names(plan.unreadable)) can't be read, so its RAW frames are unknown and nothing can be moved. Unpick it or restore the file first.")
        }
        if !plan.missing.isEmpty {
            warning("A picked panorama needs \(plan.missing.joined(separator: ", ")), not found in this folder. If you renamed files, check that they aren't among those going.")
        }
        if plan.stays.isEmpty {
            warning("Nothing is picked: everything would go. Pick at least one frame.")
        }
        if let base = model.rollBase?.frame, plan.goes.contains(where: { $0.lastPathComponent == base }) {
            warning("The roll's film base was sampled on \(base). Without it the frames keep their look, but the base can't be measured again if you change the RAW decode.")
        }
    }

    private func names(_ urls: [URL]) -> String { urls.map(\.lastPathComponent).joined(separator: ", ") }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Footer

    private func footer(_ plan: CleanUpPlan) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Move to", selection: $destination) {
                Text("“\(CleanUpMover.folderName)” subfolder").tag(CleanUpMover.Destination.rejectedFolder)
                Text("Trash").tag(CleanUpMover.Destination.trash)
            }
            .pickerStyle(.radioGroup)
            .horizontalRadioGroupLayout()
            .disabled(model.isCleaningUp)
            HStack {
                Button("Cancel", role: .cancel) { model.isCleanUpSheetShown = false }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.isCleaningUp)
                Spacer()
                if model.isCleaningUp { ProgressView().controlSize(.small) }
                Text("\(plan.stays.count) stay · \(plan.goes.count) go\(sizes.isEmpty ? "" : " · \(size(plan.goes))")")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button(destination == .trash ? "Move \(plan.goes.count) to Trash" : "Move \(plan.goes.count) to \(CleanUpMover.folderName)") {
                    run()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!plan.canRun || model.isCleaningUp)
            }
        }
    }

    private func size(_ urls: [URL]) -> String {
        urls.reduce(Int64(0)) { $0 + (sizes[$1] ?? 0) }.formatted(.byteCount(style: .file))
    }

    private func run() {
        guard !model.isCleaningUp else { return }
        model.isCleaningUp = true
        Task {
            outcome = await model.cleanUp(to: destination)
            model.isCleaningUp = false
        }
    }

    // MARK: Result

    @ViewBuilder private func result(_ o: CleanUpMover.Outcome) -> some View {
        let size = o.bytes.formatted(.byteCount(style: .file))
        if !o.moved.isEmpty {
            if let folder = o.folder {
                Label("Moved \(o.moved.count) frames (\(size)) to “\(folder.lastPathComponent)”. Delete that folder in Finder to free the space. To bring a frame back, move it and its .negconv.json file up into the roll folder and open the roll again.",
                      systemImage: "checkmark.circle")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Label("Moved \(o.moved.count) frames (\(size)) to the Trash. Empty it to free the space.",
                      systemImage: "checkmark.circle")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        if !o.problems.isEmpty {
            warning("Not everything could be moved:\n" + o.problems.prefix(6).joined(separator: "\n")
                    + (o.problems.count > 6 ? "\n… and \(o.problems.count - 6) more" : ""))
        }
        HStack {
            if let folder = o.folder, !o.moved.isEmpty {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            }
            Spacer()
            Button("Done") { model.isCleanUpSheetShown = false }.keyboardShortcut(.defaultAction)
        }
    }
}

private struct CleanUpTile: View {
    @Environment(AppModel.self) private var model
    let url: URL
    /// nil: it goes.
    let keep: CleanUpPlan.Keep?

    var body: some View {
        let selected = model.cleanUpSelection == url
        VStack(spacing: 4) {
            FrameThumbnail(url: url)
                .frame(height: 96)
                .frame(maxWidth: .infinity)
                .opacity(keep == nil ? 0.45 : 1)
                .overlay(alignment: .topTrailing) { mark.padding(4) }
            HStack(spacing: 4) {
                Text(url.deletingPathExtension().lastPathComponent)
                    .font(.caption).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 0)
                FrameBadges(url: url)
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(selected ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
        .contentShape(Rectangle())
        .onTapGesture { model.cleanUpSelection = url }
        .help(explanation)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(url.lastPathComponent), \(explanation)")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: model.isPicked(url) ? "Unpick" : "Pick") { model.togglePicked(url) }
    }

    /// Goes / stays; a click picks or unpicks, like P.
    private var mark: some View {
        Button {
            model.cleanUpSelection = url
            model.togglePicked(url)
        } label: {
            Image(systemName: keep == nil ? "xmark.circle.fill" : "checkmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, keep == nil ? Color.red : Color.green)
                .font(.title3)
                .shadow(radius: 2)
        }
        .buttonStyle(.plain)
    }

    private var explanation: String {
        switch keep {
        case nil: "Goes"
        case .picked: "Stays: picked"
        case .version: "Stays: another version of it stays"
        case .panorama(let pano): "Stays: used in \(pano.deletingPathExtension().lastPathComponent)"
        }
    }
}
