import Foundation
import SwiftUI

/// User's export choices; persisted in UserDefaults.
struct ExportSettings: Codable, Equatable {
    enum Format: String, Codable, CaseIterable, Identifiable {
        case tiff16, jpeg
        var id: String { rawValue }
        var label: String {
            switch self {
            case .tiff16: return "TIFF 16-bit · Adobe RGB"
            case .jpeg: return "JPEG 8-bit · sRGB"
            }
        }
        var fileExtension: String { self == .jpeg ? "jpg" : "tif" }
    }

    /// Where exports go.
    enum Destination: String, Codable, CaseIterable, Identifiable {
        /// Ask on the first export of each opened roll, then reuse that folder for the roll.
        case askPerRoll
        /// `<roll folder>/NegConv Export` (the pre-1.0 behaviour).
        case nextToRaws
        var id: String { rawValue }
        var label: String {
            switch self {
            case .askPerRoll: return "Ask once per roll"
            case .nextToRaws: return "Next to the RAW files (NegConv Export)"
            }
        }
    }

    var format: Format = .tiff16
    /// 0…1, JPEG only.
    var jpegQuality: Double = 0.9
    /// Long edge in pixels; 0 = full resolution.
    var maxLongEdge: Int = 0
    var destination: Destination = .askPerRoll
    /// With `askPerRoll`: write into `<chosen folder>/<roll folder name>/`.
    var subfolderPerRoll = true

    static let longEdgeChoices: [Int] = [0, 6000, 4000, 3000, 2048, 1600]

    init() {}

    /// Tolerant decoding: settings saved by older versions lack the newer keys.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ExportSettings()
        format = try c.decodeIfPresent(Format.self, forKey: .format) ?? d.format
        jpegQuality = try c.decodeIfPresent(Double.self, forKey: .jpegQuality) ?? d.jpegQuality
        maxLongEdge = try c.decodeIfPresent(Int.self, forKey: .maxLongEdge) ?? d.maxLongEdge
        destination = try c.decodeIfPresent(Destination.self, forKey: .destination) ?? d.destination
        subfolderPerRoll = try c.decodeIfPresent(Bool.self, forKey: .subfolderPerRoll) ?? d.subfolderPerRoll
    }

    private static let key = "NegConv.exportSettings"

    static func load() -> ExportSettings {
        guard let d = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(ExportSettings.self, from: d) else { return ExportSettings() }
        return s
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: Self.key) }
    }

    /// The output part (what a preset stores): format, quality, size. Not the destination.
    var output: ExportOutput {
        get { ExportOutput(format: format, jpegQuality: jpegQuality, maxLongEdge: maxLongEdge) }
        set { format = newValue.format; jpegQuality = newValue.jpegQuality; maxLongEdge = newValue.maxLongEdge }
    }

    var summary: String { output.summary }
}

/// Format, quality and size of an export (the part an export preset stores).
struct ExportOutput: Codable, Equatable {
    var format: ExportSettings.Format
    var jpegQuality: Double
    var maxLongEdge: Int

    var summary: String {
        var s = format == .jpeg ? "JPEG \(Int((jpegQuality * 100).rounded()))" : "TIFF 16-bit"
        s += maxLongEdge > 0 ? " · \(maxLongEdge) px" : " · full size"
        return s
    }
}

/// A named export output (e.g. "Web JPEG 2048"). The list lives in UserDefaults.
struct ExportPreset: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var output: ExportOutput

    private static let key = "NegConv.exportPresets"

    static let starters: [ExportPreset] = [
        ExportPreset(name: "Master TIFF 16-bit",
                     output: ExportOutput(format: .tiff16, jpegQuality: 0.9, maxLongEdge: 0)),
        ExportPreset(name: "Web JPEG 2048",
                     output: ExportOutput(format: .jpeg, jpegQuality: 0.85, maxLongEdge: 2048)),
    ]

    /// Saved list, or the starters on first run.
    static func loadAll() -> [ExportPreset] {
        guard let d = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([ExportPreset].self, from: d) else { return starters }
        return list
    }

    static func saveAll(_ list: [ExportPreset]) {
        if let d = try? JSONEncoder().encode(list) { UserDefaults.standard.set(d, forKey: key) }
    }
}

struct ExportSettingsSheet: View {
    @Environment(AppModel.self) private var model
    @State private var newPresetName = ""
    @State private var isNamingPreset = false

    var body: some View {
        @Bindable var model = model

        VStack(alignment: .leading, spacing: 14) {
            Text("Export Settings").font(.headline)

            HStack {
                Picker("Preset", selection: Binding(
                    get: { model.currentExportPreset?.id },
                    set: { id in
                        if let p = model.exportPresets.first(where: { $0.id == id }) { model.applyExportPreset(p) }
                    })) {
                    if model.currentExportPreset == nil { Text("Custom").tag(UUID?.none) }
                    ForEach(model.exportPresets) { Text($0.name).tag(UUID?.some($0.id)) }
                }
                if let p = model.currentExportPreset {
                    Button("Delete") { model.deleteExportPreset(p) }
                } else {
                    Button("Save as Preset…") {
                        newPresetName = model.exportSettings.summary
                        isNamingPreset = true
                    }
                }
            }

            Picker("Format", selection: $model.exportSettings.format) {
                ForEach(ExportSettings.Format.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.radioGroup)

            if model.exportSettings.format == .jpeg {
                HStack {
                    Text("Quality")
                    Slider(value: $model.exportSettings.jpegQuality, in: 0.5...1.0, step: 0.01)
                    Text("\(Int((model.exportSettings.jpegQuality * 100).rounded()))")
                        .monospacedDigit()
                        .frame(width: 30, alignment: .trailing)
                }
            }

            Picker("Size", selection: $model.exportSettings.maxLongEdge) {
                ForEach(ExportSettings.longEdgeChoices, id: \.self) { e in
                    Text(e == 0 ? "Full resolution" : "Long edge \(e) px").tag(e)
                }
            }

            Text(model.exportSettings.format == .jpeg
                 ? "sRGB, 8-bit: ready for web, phones and sharing. Keep TIFF for printing or further editing."
                 : "Adobe RGB, 16-bit, uncompressed: the master file for printing and further editing.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            Picker("Destination", selection: $model.exportSettings.destination) {
                ForEach(ExportSettings.Destination.allCases) { Text($0.label).tag($0) }
            }
            if model.exportSettings.destination == .askPerRoll {
                Toggle("Subfolder per roll (named after the roll folder)", isOn: $model.exportSettings.subfolderPerRoll)
                HStack {
                    Text(model.rollExportFolder.map { "This roll: \($0.path)" } ?? "This roll: asks on the first export")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Change…") { model.changeExportFolder() }
                        .disabled(model.folderURL == nil || model.isExporting)
                }
            }

            HStack {
                Spacer()
                Button("Done") { model.isExportSettingsShown = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .alert("Save Export Preset", isPresented: $isNamingPreset) {
            TextField("Name", text: $newPresetName)
            Button("Save") { model.saveExportPreset(named: newPresetName) }
            Button("Cancel", role: .cancel) {}
        }
    }
}
