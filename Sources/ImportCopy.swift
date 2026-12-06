import CryptoKit
import Foundation

// Import Rolls — copy engine, import log, duplicate index (no UI).
// Safety rules: never write, rename or delete anything on the source; never overwrite a
// destination file or merge into an existing roll folder; a frame gets its final name only
// after its bytes were read back and match the source checksum.

// MARK: - Import log (`<roll folder>/NegConv Import.json`)

struct ImportLog: Codable, Equatable {
    struct Frame: Codable, Equatable {
        var index: Int
        var file: String
        var original: String
        var captureTime: Date
        var bytes: Int64
        var sha256: String
    }

    var app: String
    var importedAt: Date
    var sourceVolume: String
    var sourcePath: String
    var frames: [Frame]

    static let fileName = "NegConv Import.json"

    static func url(for folder: URL) -> URL { folder.appendingPathComponent(fileName) }

    static func load(folder: URL) -> ImportLog? {
        guard let data = try? Data(contentsOf: url(for: folder)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { d in
            let s = try d.singleValueContainer().decode(String.self)
            guard let date = isoFractional.date(from: s) ?? isoPlain.date(from: s) else {
                throw DecodingError.dataCorrupted(.init(codingPath: d.codingPath,
                                                        debugDescription: "Bad date \(s)"))
            }
            return date
        }
        return try? dec.decode(ImportLog.self, from: data)
    }

    func save(folder: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .custom { date, e in
            var c = e.singleValueContainer()
            try c.encode(Self.isoFractional.string(from: date))
        }
        try enc.encode(self).write(to: Self.url(for: folder), options: .atomic)
    }

    // Fractional seconds kept: capture times carry SubSecTimeOriginal.
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain = ISO8601DateFormatter()
}

// MARK: - Duplicate index

/// What identifies a card file across imports: original name, size, capture second.
struct ImportFingerprint: Hashable {
    let original: String
    let bytes: Int64
    let second: Int64

    init(original: String, bytes: Int64, captureTime: Date) {
        self.original = original
        self.bytes = bytes
        self.second = Int64(captureTime.timeIntervalSince1970.rounded(.down))
    }

    init(_ s: ImportSource) { self.init(original: s.originalName, bytes: s.bytes, captureTime: s.captureTime) }
    init(_ f: ImportLog.Frame) { self.init(original: f.original, bytes: f.bytes, captureTime: f.captureTime) }
}

enum ImportIndex {
    /// Fingerprint → roll folder name, from every import log one level under `root`.
    static func build(root: URL) -> [ImportFingerprint: String] {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        var index: [ImportFingerprint: String] = [:]
        for name in names where !name.hasPrefix(".") {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            guard let log = ImportLog.load(folder: folder) else { continue }
            for f in log.frames { index[ImportFingerprint(f)] = name }
        }
        return index
    }
}

// MARK: - Verified copy of one file

enum ImportError: LocalizedError, Equatable {
    case destinationExists(String)
    case checksumMismatch(String)
    case readFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .destinationExists(let n): return "\(n) already exists — not overwritten"
        case .checksumMismatch(let n): return "\(n): copy does not match the source (checksum)"
        case .readFailed(let n): return "\(n): could not be read"
        case .cancelled: return "Cancelled"
        }
    }
}

enum VerifiedCopy {
    static let chunkSize = 4 << 20

    /// Copies `source` to `destination` via `.<name>.partial`, hashing the source while it is
    /// read, then re-reads the partial and compares before renaming it into place. Source dates
    /// are carried over. Returns the SHA-256 (hex). Leaves nothing behind on failure or cancel.
    static func copy(_ source: URL, to destination: URL,
                     isCancelled: () -> Bool = { false },
                     progress: (Int64) -> Void = { _ in }) throws -> String {
        let fm = FileManager.default
        let name = destination.lastPathComponent
        guard !fm.fileExists(atPath: destination.path) else { throw ImportError.destinationExists(name) }

        let partial = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(name).partial")
        try? fm.removeItem(at: partial)                 // only ever our own leftover
        guard fm.createFile(atPath: partial.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: partial.path])
        }
        var keepPartial = false
        defer { if !keepPartial { try? fm.removeItem(at: partial) } }

        // Copy + hash the source in one pass.
        let expected: String
        do {
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: partial)
            defer { try? output.close() }
            var hasher = SHA256()
            while true {
                if isCancelled() { throw ImportError.cancelled }
                let data: Data
                do { data = try input.read(upToCount: chunkSize) ?? Data() }
                catch { throw ImportError.readFailed(source.lastPathComponent) }
                if data.isEmpty { break }
                hasher.update(data: data)
                try output.write(contentsOf: data)
                progress(Int64(data.count))
            }
            try output.synchronize()
            expected = hex(hasher.finalize())
        }

        // Read the copy back.
        guard try hash(of: partial, isCancelled: isCancelled) == expected else {
            throw ImportError.checksumMismatch(name)
        }

        if let attrs = try? fm.attributesOfItem(atPath: source.path) {
            var keep: [FileAttributeKey: Any] = [:]
            keep[.modificationDate] = attrs[.modificationDate]
            keep[.creationDate] = attrs[.creationDate]
            try? fm.setAttributes(keep, ofItemAtPath: partial.path)
        }

        // moveItem refuses an existing destination → no overwrite even in a race.
        do { try fm.moveItem(at: partial, to: destination) }
        catch {
            if fm.fileExists(atPath: destination.path) { throw ImportError.destinationExists(name) }
            throw error
        }
        keepPartial = true                              // it is the destination now
        return expected
    }

    static func hash(of url: URL, isCancelled: () -> Bool = { false }) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let data = try h.read(upToCount: chunkSize), !data.isEmpty {
            if isCancelled() { throw ImportError.cancelled }
            hasher.update(data: data)
        }
        return hex(hasher.finalize())
    }

    private static func hex(_ d: SHA256.Digest) -> String {
        d.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - One roll

struct RollImportRequest {
    var name: RollName
    /// Included files in scan order → frame 1, 2, …
    var files: [ImportSource]
    var metadata: RollMetadata
}

struct RollImportResult {
    var folder: URL
    var copied: [ImportLog.Frame] = []
    var failures: [(original: String, message: String)] = []
    var cancelled = false
    var rollFileWritten = false

    var ok: Bool { failures.isEmpty && !cancelled }
}

enum RollImporter {
    static var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        return "NegConv \(v)"
    }

    /// Problems that block the whole import (shown before anything is copied).
    static func preflight(_ requests: [RollImportRequest], root: URL) -> [String] {
        var p: [String] = []
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: root.path, isDirectory: &isDir) || !isDir.boolValue {
            p.append("Destination folder not found: \(root.path)")
        }
        var seen: Set<String> = []
        for r in requests {
            let folder = r.name.folderName
            p += r.name.problems.map { "\(folder): \($0)" }
            if r.files.isEmpty { p.append("\(folder): no frames selected") }
            if !seen.insert(folder).inserted { p.append("\(folder): two rolls with the same name") }
            if fm.fileExists(atPath: root.appendingPathComponent(folder).path) {
                p.append("\(folder): folder already exists — choose another roll number")
            }
        }
        let needed = requests.flatMap(\.files).reduce(Int64(0)) { $0 + $1.bytes }
        if let free = (try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage,
           free < needed + needed / 20 + (200 << 20) {
            let gb = { (b: Int64) in String(format: "%.1f GB", Double(b) / 1e9) }
            p.append("Not enough free space: \(gb(needed)) needed, \(gb(free)) free")
        }
        return p
    }

    /// Creates the roll folder, copies + verifies every frame (log saved after each one, so an
    /// interrupted import still records what arrived), then writes `NegConv Roll.json` if absent.
    static func run(_ r: RollImportRequest, root: URL, sourceRoot: URL,
                    isCancelled: () -> Bool = { false },
                    progress: (Int64) -> Void = { _ in },
                    frameDone: (Int) -> Void = { _ in }) throws -> RollImportResult {
        let fm = FileManager.default
        let folder = root.appendingPathComponent(r.name.folderName, isDirectory: true)
        guard !fm.fileExists(atPath: folder.path) else {
            throw ImportError.destinationExists(r.name.folderName)
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)

        var result = RollImportResult(folder: folder)
        let volume = (try? sourceRoot.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? ""
        var log = ImportLog(app: appVersion, importedAt: Date(), sourceVolume: volume,
                            sourcePath: sourceRoot.path, frames: [])

        for (i, src) in r.files.enumerated() {
            if isCancelled() { result.cancelled = true; break }
            let file = r.name.fileName(frame: i + 1, frameCount: r.files.count, ext: src.ext)
            do {
                let sha = try VerifiedCopy.copy(src.url, to: folder.appendingPathComponent(file),
                                                isCancelled: isCancelled, progress: progress)
                let frame = ImportLog.Frame(index: i + 1, file: file, original: src.originalName,
                                            captureTime: src.captureTime, bytes: src.bytes, sha256: sha)
                result.copied.append(frame)
                log.frames.append(frame)
                try? log.save(folder: folder)
            } catch ImportError.cancelled {
                result.cancelled = true
                break
            } catch {
                result.failures.append((src.originalName, error.localizedDescription))
            }
            frameDone(i + 1)
        }

        if !result.copied.isEmpty {
            RollCounter.remember(r.name.roll)
            if RollStore.load(folder: folder) == nil {
                let roll = RollFile(decode: DecodeSettings(), base: nil, excluded: [], analysis: nil,
                                    reference: nil, metadata: r.metadata.isEmpty ? nil : r.metadata)
                result.rollFileWritten = (try? RollStore.save(roll, folder: folder)) != nil
            }
        }
        return result
    }
}
