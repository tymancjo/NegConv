import Foundation
import ImageIO

// Import Rolls from a card — model layer (no UI).
// Plan: claude/NegConv_import_plan.md in the NegConverter project.
//
// Roll folder:  <yyyy-MM-dd>_<cam>_<film>_<roll#>
// Frame file:   <yyyy-MM-dd>_<cam>_<film>_<roll#>_<NN>.<ext as on the card>
// Same scheme as `ParsedFrameName` (Retag), so imported frames, their exports and Retag agree.

// MARK: - Roll names

struct RollName: Equatable {
    /// Scan date (capture day of the roll's first frame), editable.
    var date: Date
    var camera: String
    var film: String
    var roll: Int

    var dateText: String { ParsedFrameName.dayFormatter.string(from: date) }
    var folderName: String { "\(dateText)_\(camera)_\(film)_\(roll)" }

    /// `NN` = scan order, 1-based, 2 digits (3 when the roll has more than 99 frames).
    func fileName(frame: Int, frameCount: Int, ext: String) -> String {
        let width = frameCount > 99 ? 3 : 2
        let nn = String(frame).leftPadded(to: width)
        return "\(folderName)_\(nn).\(ext)"
    }

    /// Codes go into file names with `_` as the separator: ASCII letters and digits only.
    static func isValidCode(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// Human-readable problems that block the import of this roll (empty = fine).
    var problems: [String] {
        var p: [String] = []
        if !Self.isValidCode(camera) { p.append("Camera code: letters and digits only (e.g. FEa, M645)") }
        if !Self.isValidCode(film) { p.append("Film code: letters and digits only (e.g. Portra160, HP5)") }
        if roll < 0 { p.append("Roll number must be 0 or more") }
        return p
    }

    /// Strict parse of a roll folder name (exactly date_cam_film_roll).
    static func parseFolder(_ name: String) -> RollName? {
        let parts = name.split(separator: "_", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4,
              let date = ParsedFrameName.dayFormatter.date(from: parts[0]),
              isValidCode(parts[1]), isValidCode(parts[2]),
              !parts[3].isEmpty, parts[3].allSatisfy(\.isNumber), let roll = Int(parts[3])
        else { return nil }
        return RollName(date: date, camera: parts[1], film: parts[2], roll: roll)
    }

    /// Highest roll number among roll folders directly under `root`.
    static func highestRoll(in root: URL) -> Int? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap { parseFolder($0)?.roll }.max()
    }
}

/// Last roll number handed out by an import (UserDefaults), so numbering continues even when
/// rolls end up in different destination folders.
enum RollCounter {
    private static let key = "importLastRollNumber"

    static var last: Int? {
        UserDefaults.standard.object(forKey: key) as? Int
    }

    static func remember(_ roll: Int) {
        if roll > (last ?? Int.min) { UserDefaults.standard.set(roll, forKey: key) }
    }

    /// max(last handed out, highest folder in `root`) + 1; 1 when nothing is known.
    static func next(in root: URL?) -> Int {
        let known = [last, root.flatMap { RollName.highestRoll(in: $0) }].compactMap { $0 }
        return (known.max() ?? 0) + 1
    }
}

private extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: "0", count: width - count) + self
    }
}

// MARK: - Source scan

/// One RAW file on the card (or any source folder).
struct ImportSource: Identifiable, Equatable {
    let url: URL
    var id: URL { url }
    /// EXIF DateTimeOriginal (+ SubSecTimeOriginal); file modification date when missing.
    let captureTime: Date
    let hasExifTime: Bool
    let bytes: Int64

    var originalName: String { url.lastPathComponent }
    var ext: String { url.pathExtension }
}

enum ImportScanner {
    /// Recursive listing of RAW files under `folder` (hidden files and packages skipped),
    /// sorted by capture time, then name. Reads only metadata, never pixels.
    static func scan(_ folder: URL) -> [ImportSource] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var out: [ImportSource] = []
        for case let url as URL in walker {
            guard RawDecoder.supportedExtensions.contains(url.pathExtension.lowercased()),
                  let rv = try? url.resourceValues(forKeys: Set(keys)), rv.isRegularFile == true
            else { continue }
            let exif = captureTime(of: url)
            out.append(ImportSource(url: url,
                                    captureTime: exif ?? rv.contentModificationDate ?? .distantPast,
                                    hasExifTime: exif != nil,
                                    bytes: Int64(rv.fileSize ?? 0)))
        }
        return out.sorted {
            $0.captureTime != $1.captureTime ? $0.captureTime < $1.captureTime
                                             : $0.originalName < $1.originalName
        }
    }

    /// DateTimeOriginal + SubSecTimeOriginal in local time (cameras store no zone here).
    static func captureTime(of url: URL) -> Date? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let s = exif[kCGImagePropertyExifDateTimeOriginal] as? String,
              var d = exifFormatter.date(from: s) else { return nil }
        if let sub = exif[kCGImagePropertyExifSubsecTimeOriginal] as? String,
           !sub.isEmpty, sub.allSatisfy(\.isNumber), let v = Double("0." + sub) {
            d += v
        }
        return d
    }

    private static let exifFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()
}

// MARK: - Splitting into rolls

/// Ordered source files, where rolls start, and which files are skipped.
/// Default: everything is one roll (one roll per card session is the normal case);
/// rolls are marked by hand, gap splitting is only a proposal on request.
struct ImportPlan: Equatable {
    private(set) var files: [ImportSource]
    /// Indices into `files` where a roll starts. Always contains 0 when `files` is not empty.
    private(set) var starts: Set<Int>
    var skipped: Set<URL> = []

    init(files: [ImportSource]) {
        self.files = files
        self.starts = files.isEmpty ? [] : [0]
    }

    /// Index ranges of the rolls, in order.
    var groups: [Range<Int>] {
        let s = starts.sorted()
        return s.enumerated().map { i, start in
            start..<(i + 1 < s.count ? s[i + 1] : files.count)
        }
    }

    /// Files of a roll that will be copied, in scan order (frame 1, 2, …).
    func included(_ group: Range<Int>) -> [ImportSource] {
        files[group].filter { !skipped.contains($0.url) }
    }

    /// The first file of a roll: a stable key for per-roll data while splits change.
    func key(of group: Range<Int>) -> URL { files[group.lowerBound].url }

    // Manual marking

    /// "New roll starts here" (N on a tile).
    mutating func splitBefore(_ index: Int) {
        guard index > 0, index < files.count else { return }
        starts.insert(index)
    }

    /// "Merge with previous roll" on a roll header.
    mutating func mergeWithPrevious(rollStartingAt index: Int) {
        guard index > 0 else { return }
        starts.remove(index)
    }

    /// X / space on a tile.
    mutating func toggleSkip(_ url: URL) {
        if skipped.contains(url) { skipped.remove(url) } else { skipped.insert(url) }
    }

    /// Optional proposal: a new roll wherever consecutive captures are more than
    /// `seconds` apart (a roll change on the copy stand takes a few minutes). Adds to
    /// existing manual splits, never removes them.
    mutating func splitByGaps(_ seconds: TimeInterval = 180) {
        guard files.count > 1 else { return }
        for i in 1..<files.count
        where files[i].captureTime.timeIntervalSince(files[i - 1].captureTime) > seconds {
            starts.insert(i)
        }
    }

    /// Back to one roll, nothing skipped.
    mutating func reset() {
        starts = files.isEmpty ? [] : [0]
        skipped = []
    }
}

// MARK: - Seeds

extension CameraAliases {
    /// Built-in camera codes, added to the saved table when missing (the saved table wins).
    static let seeds: [String: CameraAlias] = [
        "FEa": CameraAlias(make: "Nikon", model: "FE"),
        "FEb": CameraAlias(make: "Nikon", model: "FE"),
        "M645": CameraAlias(make: "Mamiya", model: "M645 Pro"),
    ]
}
