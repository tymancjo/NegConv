import ImageIO
import SwiftUI

/// Choose the frames of a new panorama. The selected frame and the ones shot right around it
/// are ticked to start with.
struct PanoramaSheet: View {
    @Environment(AppModel.self) private var model
    @State private var chosen: Set<URL> = []
    @State private var status: Status = .choosing
    @State private var progress = 0.0
    @State private var work: Task<Void, Never>?

    private enum Status: Equatable {
        case choosing, working, failed(String)
        /// Done, but these frames only got a position (few matching details).
        case doneWeak([String])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Panorama").font(.headline)
            Text("Tick the overlapping frames, in any order. They stay untouched: NegConv adds a panorama to the roll that you edit and export like a single RAW.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                        ForEach(frames, id: \.self) { url in tile(url).id(url) }
                    }
                    .padding(2)
                }
                .task {
                    guard chosen.isEmpty, let s = model.selection else { return }
                    let start = Panorama.isPanorama(s) ? frames.first : (try? FrameVersion.raw(s)) ?? s
                    guard let start else { return }
                    proxy.scrollTo(start, anchor: .center)
                    let all = frames
                    let found = await Task.detached(priority: .userInitiated) {
                        Panorama.burst(around: start, in: all)
                    }.value
                    if chosen.isEmpty { chosen = Set(found) }
                }
            }
            .frame(height: 380)
            .disabled(isBusy)

            switch status {
            case .choosing:
                EmptyView()
            case .working:
                ProgressView(value: progress) { Text("Finding the overlaps…").font(.callout) }
            case .failed(let text):
                Label(text, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            case .doneWeak(let names):
                Label("The panorama is in the list. \(names.joined(separator: ", ")) had little detail in common with the others and was only shifted into place: check its seam at 100 %.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if case .doneWeak = status {
                    Spacer()
                    Button("Done") { model.isPanoramaSheetShown = false }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel", role: .cancel) {
                        work?.cancel()
                        model.isPanoramaSheetShown = false
                    }
                    .keyboardShortcut(.cancelAction)
                    Spacer()
                    Text("\(chosen.count) frames").font(.callout).foregroundStyle(.secondary)
                    Button("Create Panorama") { create() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(isBusy || !(2...Panorama.maxFrames).contains(chosen.count))
                }
            }
        }
        .padding(20)
        .frame(width: 720)
        .onDisappear { work?.cancel() }
    }

    private var frames: [URL] { model.files.filter { !Panorama.isPanorama($0) && !FrameVersion.isRawVersion($0) } }

    private var isBusy: Bool {
        switch status {
        case .working, .doneWeak: true
        case .choosing, .failed: false
        }
    }

    private func tile(_ url: URL) -> some View {
        let on = chosen.contains(url)
        return Button {
            if on { chosen.remove(url) } else { chosen.insert(url) }
            if case .failed = status { status = .choosing }
        } label: {
            VStack(spacing: 4) {
                FrameThumbnail(url: url).frame(height: 96).frame(maxWidth: .infinity)
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: on ? "checkmark.circle.fill" : "circle")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, on ? Color.accentColor : .clear)
                            .shadow(radius: 2)
                            .padding(4)
                    }
                Text(url.deletingPathExtension().lastPathComponent)
                    .font(.caption).lineLimit(1).truncationMode(.head)
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(on ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.08)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func create() {
        let urls = frames.filter(chosen.contains)
        status = .working
        progress = 0
        work = Task {
            do {
                let weak = try await model.createPanorama(from: urls) { p in
                    Task { @MainActor in progress = max(progress, p) }
                }
                if weak.isEmpty { model.isPanoramaSheetShown = false } else { status = .doneWeak(weak) }
            } catch is CancellationError {
                status = .choosing
            } catch {
                status = .failed(error.localizedDescription)
            }
        }
    }
}

extension Panorama {
    /// The frame and its neighbours in the list, as long as each was shot within 15 s of the next.
    static func burst(around url: URL, in files: [URL]) -> [URL] {
        guard let i = files.firstIndex(of: url), let t = captureTime(url) else { return [url] }
        var out = [url]
        for step in [1, -1] {
            var last = t, j = i + step
            while files.indices.contains(j), out.count < maxFrames, let u = captureTime(files[j]),
                  abs(u.timeIntervalSince(last)) <= 15 {
                out.append(files[j])
                last = u
                j += step
            }
        }
        return out
    }

    private static func captureTime(_ url: URL) -> Date? { ExportMetadata.scanDate(of: url) }
}
