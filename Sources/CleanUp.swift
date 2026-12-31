import Foundation

/// Clean Up Roll: which files of a roll stay and which go. Pure bookkeeping on file names, so the
/// sheet, the menu and the move itself all use the same answer.
struct CleanUpPlan: Equatable {
    /// Why a file stays.
    enum Keep: Equatable {
        case picked
        /// A RAW frame that isn't picked itself but belongs to this picked panorama.
        case panorama(URL)
        /// Not picked itself, but another version of a photo that stays. It takes no space, and a
        /// version can't be shown without its RAW file.
        case version
    }

    private(set) var stays: [URL: Keep] = [:]
    /// In roll order.
    private(set) var goes: [URL] = []
    /// Picked panoramas whose file can't be read. Their RAW frames are unknown, so nothing may be
    /// moved until this is sorted out.
    private(set) var unreadable: [URL] = []
    /// RAW frames a picked panorama needs that aren't in the folder (renamed or already removed).
    private(set) var missing: [String] = []

    /// `panoramas`: every panorama of the roll with the names of its RAW frames, empty if its file
    /// can't be read. `originals`: every version with the name of the photo it is a version of.
    init(files: [URL], picked: Set<String>, panoramas: [URL: [String]], originals: [URL: String] = [:]) {
        var used: [String: URL] = [:]
        for pano in files where picked.contains(pano.lastPathComponent) {
            guard let frames = panoramas[pano] else { continue }
            if frames.isEmpty { unreadable.append(pano) }
            for name in frames where used[name] == nil { used[name] = pano }
        }
        let present = Set(files.map(\.lastPathComponent))
        missing = used.keys.filter { !present.contains($0) }.sorted()
        for url in files {
            let name = url.lastPathComponent
            if picked.contains(name) {
                stays[url] = .picked
            } else if let pano = used[name] {
                stays[url] = .panorama(pano)
            }
        }
        // All versions of a photo stay or go together.
        func photo(_ url: URL) -> String { originals[url] ?? url.lastPathComponent }
        let kept = Set(stays.keys.map(photo))
        for url in files where stays[url] == nil {
            if kept.contains(photo(url)) { stays[url] = .version } else { goes.append(url) }
        }
    }

    /// Something to keep, something to move, and no doubt about what belongs to the picks.
    var canRun: Bool { !stays.isEmpty && !goes.isEmpty && unreadable.isEmpty }
}

/// Moves RAW files and panoramas out of a roll, each together with its edit file. Nothing is ever
/// deleted or overwritten.
enum CleanUpMover {
    enum Destination: Hashable {
        case rejectedFolder, trash
    }

    static let folderName = "_rejected"

    /// A file and the ones that travel with it.
    struct Item {
        var main: URL
        var companions: [URL]

        var existing: [URL] { [main] + companions.filter { FileManager.default.fileExists(atPath: $0.path) } }

        var byteCount: Int64 {
            existing.reduce(0) { sum, url in
                sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
        }
    }

    struct Outcome {
        var moved: [URL] = []
        var bytes: Int64 = 0
        /// The `_rejected` folder used (nil for the Trash).
        var folder: URL?
        var problems: [String] = []
    }

    static func run(_ items: [Item], in roll: URL, to destination: Destination) -> Outcome {
        var out = Outcome()
        if destination == .rejectedFolder {
            let folder = freeFolder(for: items, in: roll)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                out.problems.append("Couldn't create \(folder.lastPathComponent): \(error.localizedDescription)")
                return out
            }
            out.folder = folder
        }
        for item in items {
            let bytes = item.byteCount
            do {
                try move(item, to: out.folder)
                out.moved.append(item.main)
                out.bytes += bytes
            } catch {
                out.problems.append("\(item.main.lastPathComponent): \(error.localizedDescription)")
                // Gone although its edit file wasn't: the roll must not keep listing it.
                if !FileManager.default.fileExists(atPath: item.main.path) { out.moved.append(item.main) }
            }
        }
        return out
    }

    /// `_rejected`, or `_rejected 2`, … if an earlier clean-up left files with the same names there.
    /// The files keep their names, because panoramas and edit files find their RAW files by name.
    static func freeFolder(for items: [Item], in roll: URL) -> URL {
        let names = items.flatMap { [$0.main] + $0.companions }.map(\.lastPathComponent)
        var n = 1
        while true {
            let folder = roll.appendingPathComponent(n == 1 ? folderName : "\(folderName) \(n)", isDirectory: true)
            let taken = names.contains {
                FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
            }
            if !taken { return folder }
            n += 1
        }
    }

    /// All files of the item, or none: if one can't be moved, those already moved are put back.
    private static func move(_ item: Item, to folder: URL?) throws {
        let fm = FileManager.default
        var done: [(from: URL, to: URL)] = []
        do {
            for url in item.existing {
                if let folder {
                    let target = folder.appendingPathComponent(url.lastPathComponent)
                    try fm.moveItem(at: url, to: target)
                    done.append((url, target))
                } else {
                    var result: NSURL?
                    try fm.trashItem(at: url, resultingItemURL: &result)
                    if let result { done.append((url, result as URL)) }
                }
            }
        } catch {
            for d in done.reversed() { try? fm.moveItem(at: d.to, to: d.from) }
            throw error
        }
    }
}
