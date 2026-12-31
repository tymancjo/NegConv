import AppKit
import Foundation

/// File names of one export: which frames would land on files that are already there, and what to
/// call them instead. Decided for the whole export before the first frame is rendered.
///
/// - A name is given only once per export, whatever the answer: frames that share a name
///   (`A.NEF` + `A.CR3`, or versions of one RAW) get `A.jpg`, `A-2.jpg`….
/// - A black & white frame uses `A_BW.jpg` when `A.jpg` is taken; `-2`, `-3`… come after that.
///   The number follows a dash, because `_2` would read as a frame number in Retag.
struct ExportNaming {
    struct Frame {
        /// File name of the RAW without its extension.
        var stem: String
        var isBlackWhite = false
    }

    let frames: [Frame]
    let fileExtension: String
    /// Names (without extension) of all photos in the roll: made-up names stay clear of them.
    let rollStems: Set<String>
    /// Is a file with this name in the export folder?
    let exists: (String) -> Bool

    init(frames: [Frame], fileExtension: String, rollStems: [String], exists: @escaping (String) -> Bool) {
        self.frames = frames
        self.fileExtension = fileExtension
        self.rollStems = Set(rollStems.map { $0.lowercased() })
        self.exists = exists
    }

    /// Names that may overwrite, in the order of `frames`. A black & white frame that has its own
    /// `_BW` file goes there, not over the colour one.
    var replacing: [String] {
        assign { frame, claimed in
            let bw = frame.stem + "_BW"
            if frame.isBlackWhite, isUsable(bw, of: frame, claimed), exists(fileName(bw)) { return bw }
            return firstName(for: frame) { isUsable($0, of: frame, claimed) }
        }
    }

    /// Names that leave every existing file alone, in the order of `frames`.
    var keepingBoth: [String] {
        assign { frame, claimed in
            firstName(for: frame) { isUsable($0, of: frame, claimed) && !exists(fileName($0)) }
        }
    }

    private func fileName(_ stem: String) -> String { stem + "." + fileExtension }

    /// Colour frames choose first, so the plain name goes to the colour version of a photo.
    /// Claimed names are compared without case, like the usual Mac disk does.
    private func assign(_ choose: (Frame, Set<String>) -> String) -> [String] {
        var names = [String](repeating: "", count: frames.count)
        var claimed: Set<String> = []
        let order = frames.indices.filter { !frames[$0].isBlackWhite }
            + frames.indices.filter { frames[$0].isBlackWhite }
        for i in order {
            let stem = choose(frames[i], claimed)
            claimed.insert(stem.lowercased())
            names[i] = fileName(stem)
        }
        return names
    }

    private func isUsable(_ stem: String, of frame: Frame, _ claimed: Set<String>) -> Bool {
        let key = stem.lowercased()
        return !claimed.contains(key) && (stem == frame.stem || !rollStems.contains(key))
    }

    /// `A`, (`A_BW`), then `A-2`, `A-3`… or `A_BW-2`, `A_BW-3`….
    private func firstName(for frame: Frame, where isFree: (String) -> Bool) -> String {
        if isFree(frame.stem) { return frame.stem }
        let base = frame.isBlackWhite ? frame.stem + "_BW" : frame.stem
        if frame.isBlackWhite, isFree(base) { return base }
        var n = 2
        while !isFree("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }

    // MARK: Question

    /// File names for this export, asking once if files would be overwritten. nil = cancelled.
    @MainActor
    func resolve(folderName: String) -> [String]? {
        let replacing = replacing
        let taken = replacing.indices.filter { exists(replacing[$0]) }
        guard !taken.isEmpty else { return replacing }
        let keeping = keepingBoth
        let alert = Self.question(taken: taken.map { replacing[$0] }, example: keeping[taken[0]],
                                  total: frames.count, folderName: folderName)
        switch alert.runModal() {
        case .alertFirstButtonReturn: return keeping
        case .alertSecondButtonReturn: return replacing
        default: return nil
        }
    }

    @MainActor
    static func question(taken: [String], example: String, total: Int, folderName: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        if taken.count == 1 {
            alert.messageText = "“\(taken[0])” already exists in “\(folderName)”."
            alert.informativeText = "Keep Both saves the new one as “\(example)”. Replace overwrites the old file."
        } else {
            alert.messageText = "\(taken.count) of \(total) files already exist in “\(folderName)”."
            var list = taken.prefix(4).joined(separator: "\n")
            if taken.count > 4 { list += "\nand \(taken.count - 4) more" }
            alert.informativeText = list + "\n\nKeep Both gives the new files another name, such as “\(example)”. "
                + "Replace overwrites the old files. Your answer is used for the whole export."
        }
        alert.addButton(withTitle: "Keep Both")
        alert.addButton(withTitle: "Replace").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return alert
    }
}
