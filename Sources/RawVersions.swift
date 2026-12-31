import CoreImage
import Foundation
import SwiftUI

/// Versions of Apple's RAW decoder. macOS updates can bring a new one, which would change how a
/// finished edit looks, so every edit is saved with the version it was made with and keeps it.
///
/// Which version is used unless one is set is decided by macOS, per camera. It isn't always the
/// highest: macOS 27.2 also has 9 for the D810, but uses 7.
///
/// In memory `rawVersion == nil` means "the version macOS uses by default on this Mac"; a version is
/// only named there when it is another one. The files always name it. Nothing in the app therefore
/// changes (cached thumbnails, roll analysis, undo) until macOS changes its default.
enum RawVersions {
    private struct Known { var standard: String; var supported: [String] }
    private static let lock = NSLock()
    /// By camera (see `cameraKey`): asking CIRAWFilter takes about 70 ms, so not for every file.
    nonisolated(unsafe) private static var known: [String: Known] = [:]
    nonisolated(unsafe) private static var keys: [URL: String] = [:]

    /// File type and camera model; the file itself if its camera can't be read.
    private static func cameraKey(_ raw: URL) -> String {
        lock.lock()
        let k = keys[raw]
        lock.unlock()
        if let k { return k }
        let camera = RawDecoder.cameraModel(raw)
        let new = camera == "—" ? raw.path : "\(raw.pathExtension.lowercased()) \(camera)"
        lock.lock(); defer { lock.unlock() }
        keys[raw] = new
        return new
    }

    private static func lookUp(_ key: String) -> Known? {
        lock.lock(); defer { lock.unlock() }
        return known[key]
    }

    /// Remember what a new filter offers. Call it before a version is set on the filter.
    static func note(_ url: URL, _ filter: CIRAWFilter) {
        let key = cameraKey(url)
        guard lookUp(key) == nil else { return }
        let k = Known(standard: filter.decoderVersion.rawValue, supported: filter.supportedDecoderVersions.map(\.rawValue))
        lock.lock(); defer { lock.unlock() }
        known[key] = k
    }

    private static func versions(_ raw: URL) -> Known? {
        let key = cameraKey(raw)
        if let k = lookUp(key) { return k }
        guard let f = CIRAWFilter(imageURL: raw) else { return nil }
        note(raw, f)
        return lookUp(key)
    }

    /// Look up many RAW files at once: the cameras in parallel, then one file of each new camera.
    static func prepare(_ raws: [URL]) {
        let raws = Array(Set(raws))
        DispatchQueue.concurrentPerform(iterations: raws.count) { i in
            autoreleasepool { _ = cameraKey(raws[i]) }
        }
        var first: [String: URL] = [:]
        for raw in raws {
            let k = cameraKey(raw)
            if first[k] == nil, lookUp(k) == nil { first[k] = raw }
        }
        let new = Array(first.values)
        DispatchQueue.concurrentPerform(iterations: new.count) { i in
            autoreleasepool { _ = versions(new[i]) }
        }
    }

    /// The version macOS uses by default for this file. nil if the RAW file can't be read.
    static func standard(for raw: URL) -> String? { versions(raw)?.standard }

    /// Memory → file: the version in use, by name. nil if the RAW file can't be read.
    static func saved(_ version: String?, for raw: URL) -> String? { version ?? standard(for: raw) }

    /// File → memory: nil if it is the one macOS uses by default here.
    static func loaded(_ version: String?, for raw: URL) -> String? {
        version == nil || version == standard(for: raw) ? nil : version
    }

    static func isAvailable(_ version: String, for raw: URL) -> Bool { versions(raw)?.supported.contains(version) == true }

    /// The version to decode with: `wanted` if this Mac has it. If macOS dropped it, the next newer
    /// one; if it comes from a newer macOS, nil = the one macOS uses by default here.
    static func closest(to wanted: String, in supported: [String]) -> String? {
        if supported.contains(wanted) { return wanted }
        func number(_ s: String) -> Int? { Int(s.prefix { $0.isNumber }) }
        guard let w = number(wanted) else { return nil }
        return supported.compactMap { v in number(v).map { (v, $0) } }.filter { $0.1 > w }.min { $0.1 < $1.1 }?.0
    }
}

/// Shown only when the open photo is not decoded with the version macOS uses by default.
struct RawVersionNote: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let url = model.selection, let version = model.openRawVersion {
            let ownDecode = model.open.usesOwnDecode
            let raw = Panorama.metadataSource(url)
            let subject = ownDecode ? "This photo" : "This roll"
            InspectorGroup {
                Text(RawVersions.isAvailable(version, for: raw)
                     ? "\(subject) keeps the RAW decoder it was edited with (version \(version)). This Mac normally uses version \(RawVersions.standard(for: raw) ?? "—")."
                     : "\(subject) was edited with RAW decoder version \(version), which this Mac doesn't have. The closest one is used, so it can look slightly different.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(ownDecode ? "Use Current" : "Use Current for Roll") { model.useCurrentRawVersion() }
                        .controlSize(.small)
                        .help("Decode with the version this Mac normally uses. The look can change slightly. ⌘Z goes back.")
                }
            } footer: { EmptyView() }
        }
    }
}
