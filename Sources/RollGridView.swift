import SwiftUI

/// Lightroom-style contact sheet of the roll, shown in place of the preview (G; E or
/// double-click / Return back to the loupe). Tiles show the edited positive when a frame has
/// a film base (its own or the roll's), otherwise the camera's embedded negative.
struct RollGridView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("gridTileSize") private var tileSize: Double = 190

    private let spacing: CGFloat = 12
    private let padding: CGFloat = 16

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: tileSize), spacing: spacing)],
                                  spacing: spacing) {
                            ForEach(frames, id: \.url) { number, url in
                                GridTile(url: url, number: number, height: tileSize * 0.72)
                                    .id(url)
                                    .onTapGesture(count: 2) {
                                        model.selection = url
                                        model.viewMode = .loupe
                                    }
                                    .simultaneousGesture(TapGesture().onEnded { model.selection = url })
                                    .contextMenu { FrameContextMenu(url: url) }
                            }
                        }
                        .padding(padding)
                    }
                    .onAppear {
                        updateColumns(width: geo.size.width)
                        if let s = model.selection { proxy.scrollTo(s, anchor: .center) }
                    }
                    .onChange(of: model.selection) { _, s in
                        if let s { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(s) } }
                    }
                    .onChange(of: geo.size.width) { _, w in updateColumns(width: w) }
                    .onChange(of: tileSize) { _, _ in updateColumns(width: geo.size.width) }
                }
            }

            Divider()
            HStack(spacing: 8) {
                Text("\(model.files.count) frames · \(model.pickedFiles.count) picked · \(model.editedCount) edited")
                    .font(.callout).foregroundStyle(.secondary)
                PicksOnlyToggle()
                Spacer()
                Text("E or double-click to edit · arrows to move · P to pick")
                    .font(.caption).foregroundStyle(.tertiary)
                Image(systemName: "square.grid.3x3").foregroundStyle(.secondary)
                Slider(value: $tileSize, in: 110...380)
                    .frame(width: 150)
                    .controlSize(.small)
                Image(systemName: "square.grid.2x2").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.bar)
        }
    }

    /// Frames shown, with their number in the whole roll.
    private var frames: [(number: Int, url: URL)] {
        let shown = Set(model.visibleFiles)
        return model.files.enumerated().filter { shown.contains($0.element) }.map { ($0.offset + 1, $0.element) }
    }

    /// Same arithmetic as the adaptive grid: as many tiles of at least `tileSize` as fit.
    private func updateColumns(width: CGFloat) {
        let usable = width - 2 * padding + spacing
        model.gridColumns = max(1, Int(usable / (CGFloat(tileSize) + spacing)))
    }
}

private struct GridTile: View {
    @Environment(AppModel.self) private var model
    let url: URL
    let number: Int
    let height: Double

    var body: some View {
        let selected = model.selection == url
        VStack(spacing: 6) {
            FrameThumbnail(url: url)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .opacity(model.isExcluded(url) ? 0.45 : 1)
            HStack(spacing: 4) {
                Text("\(number)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(url.deletingPathExtension().lastPathComponent)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                FrameBadges(url: url)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(selected ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
        .contentShape(Rectangle())
    }
}

/// A frame's thumbnail (aspect fit), or a spinner while it is being made.
struct FrameThumbnail: View {
    @Environment(AppModel.self) private var model
    let url: URL

    var body: some View {
        ThumbnailImage(image: model.thumbnails.images[url])
    }
}

/// Shared by the main window and the Retag window.
struct ThumbnailImage: View {
    let image: CGImage?

    var body: some View {
        if let image {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
        } else {
            ZStack {
                Color.secondary.opacity(0.06)
                ProgressView().controlSize(.small)
            }
        }
    }
}

/// Shows only the picked frames in the list and the grid.
struct PicksOnlyToggle: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Toggle(isOn: $model.picksOnly) {
            Label("Picks Only", systemImage: model.picksOnly ? "flag.fill" : "flag")
        }
        .toggleStyle(.button)
        .controlSize(.small)
        .disabled(model.rollPicked.isEmpty && !model.picksOnly)
        .help("Show only picked frames (P picks the selected frame)")
    }
}

/// Status icons of a frame: panorama, part of a panorama, picked, excluded, dense/thin, reference, roll-base frame, edited.
struct FrameBadges: View {
    @Environment(AppModel.self) private var model
    let url: URL

    var body: some View {
        HStack(spacing: 4) {
            if Panorama.isPanorama(url) {
                Image(systemName: "pano.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Panorama")
            }
            if let panoramas = model.panoramasByFrame[url.lastPathComponent] {
                let picked = panoramas.contains(where: model.isPicked)
                Image(systemName: "pano")
                    .font(.caption)
                    .foregroundStyle(picked ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .help(picked ? "Used in a picked panorama: Clean Up Roll keeps it"
                                 : "Used in a panorama that isn't picked")
            }
            if let original = model.originals[url] {
                Image(systemName: "square.on.square")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Version of \((original as NSString).deletingPathExtension)")
            }
            if model.isPicked(url) {
                Image(systemName: "flag.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help("Picked (P)")
            }
            if model.isExcluded(url) {
                Image(systemName: "minus.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Excluded from roll analysis")
            }
            if let e = model.rollAnalysis?.exposure(of: url.lastPathComponent) {
                ExposureBadge(exposure: e)
                    .help(e.help)
            }
            if model.referenceName == url.lastPathComponent {
                Image(systemName: "pin.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Reference frame")
            }
            if model.rollBase?.frame == url.lastPathComponent {
                Image(systemName: "eyedropper")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Roll base sampled here")
            }
            if model.isEdited(url) {
                Image(systemName: "slider.horizontal.3")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Edited")
            }
        }
    }
}

struct FrameContextMenu: View {
    @Environment(AppModel.self) private var model
    let url: URL

    var body: some View {
        Button(model.isPicked(url) ? "Unpick" : "Pick") { model.togglePicked(url) }
        Divider()
        Button("Paste Settings Here") { model.pasteSettings(into: url) }
            .disabled(model.clipboard == nil)
        Button("Set as Reference") { model.selection = url; model.setReference() }
        Button(model.isExcluded(url) ? "Include in Roll Analysis" : "Exclude from Roll Analysis") {
            model.toggleExcluded(url)
        }
        .disabled(FrameVersion.isRawVersion(url))
        Divider()
        Button("Reset Frame") { model.resetFrame(url) }
        Divider()
        Button("New Version") { model.newVersion(of: url) }
        Button("New Panorama…") { model.selection = url; model.isPanoramaSheetShown = true }
        if model.originals[url] != nil || FrameVersion.isRawVersion(url) {
            Button("Move Version to Trash") { model.trashVirtual(url) }
        } else if Panorama.isPanorama(url) {
            Button("Move Panorama to Trash") { model.trashVirtual(url) }
        }
    }
}

/// Small "Dense" / "Thin" tag for a frame whose density range is far off the roll's.
struct ExposureBadge: View {
    let exposure: FrameExposure

    var body: some View {
        Text(exposure.label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .foregroundStyle(.white)
            .background(exposure == .dense ? Color.orange : Color.blue, in: RoundedRectangle(cornerRadius: 3))
    }
}
