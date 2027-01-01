import ImageIO
import SwiftUI

/// What the camera wrote into a RAW file, as far as the info overlay shows it. Anything the camera
/// didn't know (e.g. aperture and focal length of a manual lens it wasn't told about) is nil.
struct CameraInfo: Equatable, Sendable {
    var camera = ""                 // "D810"
    var focalLength: Double?        // mm
    var exposureTime: Double?       // s
    var aperture: Double?           // f-number
    var iso: Int?
    var exposureBias: Double?       // EV, nil when 0
    var date: Date?

    /// Of the RAW file behind `url`: for a panorama its reference frame (the one whose EXIF the
    /// export gets, too), for a version the original. Reads only the header, no pixels.
    static func read(_ url: URL) -> CameraInfo {
        var info = CameraInfo()
        guard let src = CGImageSourceCreateWithURL(Panorama.metadataSource(url) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return info }
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        func positive(_ key: CFString) -> Double? {
            (exif[key] as? NSNumber).map(\.doubleValue).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        }
        info.camera = name(make: tiff[kCGImagePropertyTIFFMake] as? String ?? "",
                           model: tiff[kCGImagePropertyTIFFModel] as? String ?? "")
        info.focalLength = positive(kCGImagePropertyExifFocalLength)
        info.exposureTime = positive(kCGImagePropertyExifExposureTime)
        info.aperture = positive(kCGImagePropertyExifFNumber)
        info.iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first.map(\.intValue).flatMap { $0 > 0 ? $0 : nil }
        info.exposureBias = (exif[kCGImagePropertyExifExposureBiasValue] as? NSNumber).map(\.doubleValue)
            .flatMap { $0.isFinite && abs($0) > 0.05 ? $0 : nil }
        info.date = (exif[kCGImagePropertyExifDateTimeOriginal] as? String).flatMap(ExportMetadata.exifFormatter.date(from:))
        return info
    }

    /// "NIKON CORPORATION" + "NIKON D810" → "D810"; "Canon" + "Canon EOS R5" → "EOS R5".
    static func name(make: String, model: String) -> String {
        let model = model.trimmingCharacters(in: .whitespaces)
        guard let brand = make.split(separator: " ").first,
              let r = model.range(of: brand + " ", options: [.caseInsensitive, .anchored]) else { return model }
        return String(model[r.upperBound...])
    }

    /// "1/250 s", "1/3 s", "0.8 s", "30 s".
    static func shutter(_ t: Double) -> String {
        let r = 1 / t
        if t < 0.95, r >= 3.5 || abs(r - r.rounded()) < 0.05 { return "1/\(Int(r.rounded())) s" }
        return "\(number(t)) s"
    }

    /// "1/250 s · f/8 · ISO 100 · +0.7 EV"
    var exposure: String {
        PhotoInfoOverlay.joined(exposureTime.map(Self.shutter), aperture.map { "f/\(Self.number($0))" },
                                iso.map { "ISO \($0)" }, exposureBias.map { "\($0 < 0 ? "-" : "+")\(Self.number(abs($0))) EV" })
    }

    /// At most one decimal, none if it is zero.
    static func number(_ v: Double) -> String {
        let r = (v * 10).rounded() / 10
        return r == r.rounded() ? "\(Int(r))" : String(format: "%.1f", r)
    }
}

/// Small text in the corner of the photo (I): camera, exposure, date, file name and NegConv's own
/// marks. Drawn by SwiftUI above the preview, so it never gets into an export.
struct PhotoInfoOverlay: View {
    nonisolated static let storageKey = "showPhotoInfo"

    @Environment(AppModel.self) private var model
    @AppStorage(Self.storageKey) private var enabled = false
    @State private var loaded: (url: URL, info: CameraInfo)?

    var body: some View {
        // While cropping it would sit on the corner handle.
        if enabled, model.tool != .crop, let url = model.selection {
            let info = loaded?.url == url ? loaded?.info : nil
            VStack(alignment: .leading, spacing: 3) {
                if model.open.isPositive { digital(info) } else { film(info) }
                Text(url.deletingPathExtension().lastPathComponent)
                    .foregroundStyle(.secondary)
                PhotoMarks(url: url)
            }
            .font(.callout.monospacedDigit())
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .task(id: url) {
                let info = await Task.detached(priority: .userInitiated) { CameraInfo.read(url) }.value
                if !Task.isCancelled { loaded = (url, info) }
            }
        }
    }

    /// Lines without text stay while the file is being read, so the box doesn't jump.
    @ViewBuilder
    private func digital(_ info: CameraInfo?) -> some View {
        line(info.map { Self.joined($0.camera, Self.millimetres($0.focalLength)) }).fontWeight(.semibold)
        line(info?.exposure)
        line(info.map { Self.dateText($0.date) })
    }

    /// Film: the RAW file only describes the scan. What was shot comes from Roll Info and the
    /// frame's Shooting Data, with the same fallbacks as in the export; the scan gets one line.
    @ViewBuilder
    private func film(_ info: CameraInfo?) -> some View {
        let roll = model.rollMeta, frame = model.open.meta
        let lens = frame.lens.isEmpty ? roll.lens : frame.lens
        let focal = frame.focalLength ?? (frame.lens.isEmpty ? roll.focalLength : nil)
        let shot = Self.joined(roll.cameraSummary, lens.isEmpty ? Self.millimetres(focal.map(Double.init)) : lens)
        let exposure = Self.joined(frame.exposureTime.map(CameraInfo.shutter) ?? frame.shutter,
                                   frame.aperture.flatMap { $0 > 0 ? "f/\(CameraInfo.number(Double($0)))" : nil })
        let date = frame.date.map { Self.dateText($0) }
            ?? roll.date.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? ""
        if !shot.isEmpty { Text(shot).fontWeight(.semibold) }
        if !roll.filmSummary.isEmpty { Text(roll.filmSummary) }
        if !exposure.isEmpty { Text(exposure) }
        if !date.isEmpty { Text(date) }
        line(info.map { "Scan: " + Self.joined($0.camera, $0.exposure) })
            .foregroundStyle(.secondary)
    }

    /// nil = not read yet (keeps its place), empty = nothing to show.
    @ViewBuilder
    private func line(_ text: String?) -> some View {
        if text != "" { Text(text ?? " ") }
    }

    nonisolated static func joined(_ parts: String?...) -> String {
        parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private static func millimetres(_ f: Double?) -> String? {
        f.flatMap { $0 > 0 ? "\(CameraInfo.number($0)) mm" : nil }
    }

    private static func dateText(_ d: Date?) -> String {
        d?.formatted(date: .abbreviated, time: .shortened) ?? ""
    }
}

/// Picked, panorama, part of a panorama, version: the same icons as in the list, with words.
private struct PhotoMarks: View {
    @Environment(AppModel.self) private var model
    let url: URL

    var body: some View {
        if model.isPicked(url) {
            mark("Picked", "flag.fill", .orange)
        }
        if Panorama.isPanorama(url) {
            let n = model.panoramaFrames[url]?.count ?? 0
            mark(n > 0 ? "Panorama of \(n) frames" : "Panorama", "pano.fill")
        }
        if let panoramas = model.panoramasByFrame[url.lastPathComponent], !panoramas.isEmpty {
            // A panorama and its versions count as one.
            let names = panoramas.map { model.originals[$0] ?? $0.lastPathComponent }
                .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            mark(names.count == 1 ? "Part of \((names[0] as NSString).deletingPathExtension)"
                                  : "Part of \(names.count) panoramas",
                 "pano", panoramas.contains(where: model.isPicked) ? .orange : nil)
        }
        if let original = model.originals[url] {
            mark("Version of \((original as NSString).deletingPathExtension)", "square.on.square")
        }
    }

    private func mark(_ text: String, _ icon: String, _ colour: Color? = nil) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .foregroundStyle(colour.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
                .frame(width: 16)
            Text(text)
        }
        .font(.caption)
    }
}

/// View ▸ Photo Info.
struct PhotoInfoToggle: View {
    @AppStorage(PhotoInfoOverlay.storageKey) private var enabled = false
    var body: some View {
        Toggle("Photo Info (I)", isOn: $enabled)
    }
}

extension AppModel {
    /// I: show / hide the photo info (editor only; the grid doesn't have it).
    func handleInfoKey(_ event: NSEvent) -> Bool {
        guard viewMode == .loupe, selection != nil,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              event.charactersIgnoringModifiers?.lowercased() == "i" else { return false }
        if event.type == .keyDown, !event.isARepeat {
            let d = UserDefaults.standard
            d.set(!d.bool(forKey: PhotoInfoOverlay.storageKey), forKey: PhotoInfoOverlay.storageKey)
        }
        return true
    }
}
