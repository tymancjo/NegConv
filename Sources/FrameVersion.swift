import Foundation

/// Another version of a photo: the same picture with edits of its own, e.g. one in colour and one
/// in black and white. The RAW file is not duplicated.
///
/// - Version of a RAW file: `<name> v2.negcopy`, a small JSON file that names the RAW file.
/// - Version of a panorama: `<name> v2.negpano`, a second panorama file that says in `versionOf`
///   where it comes from.
///
/// Either way a version is a file with a name of its own, so its edits, its pick and its export
/// are kept apart from the original's like those of any other photo. RAW files and edit files made
/// before versions existed are not touched.
struct FrameVersion: Codable, Equatable {
    static let fileExtension = "negcopy"

    var app = "NegConv"
    var version = 1
    /// File name of the RAW file in the same folder.
    var source: String

    enum Failure: LocalizedError {
        case damaged(String)
        case missing(version: String, source: String)

        var errorDescription: String? {
            switch self {
            case .damaged(let name): "\(name) can't be read."
            case .missing(let version, let source): "\(version) needs \(source), which isn't in this folder any more."
            }
        }
    }

    /// A version of a RAW file (versions of panoramas are panoramas).
    static func isRawVersion(_ url: URL) -> Bool { url.pathExtension.lowercased() == fileExtension }

    static func load(_ url: URL) throws -> FrameVersion {
        guard let data = try? Data(contentsOf: url), let v = try? JSONDecoder().decode(FrameVersion.self, from: data),
              !v.source.isEmpty, !v.source.contains("/"), !isRawVersion(URL(fileURLWithPath: v.source))
        else { throw Failure.damaged(url.lastPathComponent) }
        return v
    }

    /// The file to decode for `url`: the RAW file of a version, else the file itself.
    static func raw(_ url: URL) throws -> URL {
        guard isRawVersion(url) else { return url }
        let source = url.deletingLastPathComponent().appendingPathComponent(try load(url).source)
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw Failure.missing(version: url.deletingPathExtension().lastPathComponent, source: source.lastPathComponent)
        }
        return source
    }

    /// File name of the photo `url` is a version of; nil if it is an original (or can't be read).
    static func original(of url: URL) -> String? {
        if isRawVersion(url) { return try? load(url).source }
        if Panorama.isPanorama(url) { return (try? Panorama.load(url))?.versionOf }
        return nil
    }

    /// Write a new version of `url` next to it; its number is one above the highest in the folder.
    /// `original` is the name of the photo that `url` itself is a version of, if it is one.
    static func create(from url: URL, original: String?) throws -> URL {
        let folder = url.deletingLastPathComponent()
        let source = original ?? url.lastPathComponent
        let stem = (source as NSString).deletingPathExtension
        // Edit files count too: a leftover one must not turn up in the new version.
        let taken = try FileManager.default.contentsOfDirectory(atPath: folder.path).compactMap { name -> Int? in
            guard name.hasPrefix("\(stem) v") else { return nil }
            return Int(name.dropFirst(stem.count + 2).prefix { $0 != "." })
        }
        let name = "\(stem) v\(max(taken.max() ?? 1, 1) + 1)"
        if Panorama.isPanorama(url) {
            var p = try Panorama.load(url)
            p.versionOf = source
            let new = folder.appendingPathComponent(name).appendingPathExtension(Panorama.fileExtension)
            try p.save(to: new)
            return new
        }
        let new = folder.appendingPathComponent(name).appendingPathExtension(fileExtension)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(FrameVersion(source: source)).write(to: new, options: .atomic)
        return new
    }

    /// Roll order: by name, each version right after its original.
    static func sorted(_ files: [URL], originals: [URL: String]) -> [URL] {
        func before(_ a: String, _ b: String) -> Bool { a.localizedStandardCompare(b) == .orderedAscending }
        return files.map { (url: $0, name: $0.lastPathComponent, original: originals[$0]) }.sorted { a, b in
            let x = a.original ?? a.name, y = b.original ?? b.name
            if x != y { return before(x, y) }
            if (a.original == nil) != (b.original == nil) { return a.original == nil }
            return before(a.name, b.name)
        }.map(\.url)
    }
}
