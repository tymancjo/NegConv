import AppKit
import SwiftUI

/// A named development preset: a saved "Copy Settings" plus which groups it pastes.
/// One JSON file per preset in `Application Support/NegConv/Presets/`; the file name is the
/// preset name, so presets can be renamed or deleted in Finder.
struct DevPreset: Identifiable, Equatable {
    struct File: Codable, Equatable {
        var options: AppModel.PasteOptions
        var recipe: EditRecipe
    }

    var name: String
    var url: URL
    var file: File
    var id: URL { url }
}

enum DevPresetStore {
    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("NegConv/Presets", isDirectory: true)
    }

    static func loadAll() -> [DevPreset] {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return items
            .filter { $0.pathExtension.lowercased() == "json" }
            .compactMap { u in
                guard let d = try? Data(contentsOf: u),
                      let f = try? JSONDecoder().decode(DevPreset.File.self, from: d) else { return nil }
                return DevPreset(name: u.deletingPathExtension().lastPathComponent, url: u, file: f)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Writes (or replaces) the preset file. Slashes and colons in the name become dashes.
    static func save(name: String, file: DevPreset.File) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(file).write(to: folder.appendingPathComponent(safe).appendingPathExtension("json"),
                                   options: .atomic)
    }
}

extension AppModel {
    func reloadDevPresets() {
        let list = DevPresetStore.loadAll()
        if list != devPresets { devPresets = list }
    }

    func showSavePresetSheet() {
        guard selection != nil else { return }
        isSavePresetSheetShown = true
    }

    func applyDevPreset(_ p: DevPreset, toAll: Bool) {
        applySettings(p.file.recipe, options: p.file.options, toAll: toAll, isPreset: true)
    }

    func deleteDevPreset(_ p: DevPreset) {
        try? FileManager.default.trashItem(at: p.url, resultingItemURL: nil)
        reloadDevPresets()
    }

    func showPresetsFolder() {
        try? FileManager.default.createDirectory(at: DevPresetStore.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(DevPresetStore.folder)
    }
}

/// The group toggles shared by Paste Settings and Save Preset.
struct PasteOptionsForm: View {
    @Binding var options: AppModel.PasteOptions

    var body: some View {
        Toggle("Negative / Positive mode", isOn: $options.mode)
        VStack(alignment: .leading, spacing: 6) {
            Text("Geometry").font(.subheadline).foregroundStyle(.secondary)
            Toggle("Rotation, flip and straighten", isOn: $options.orientation)
            Toggle("Crop", isOn: $options.crop)
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("Inversion").font(.subheadline).foregroundStyle(.secondary)
            Toggle("Film base area (each frame measures its own base)", isOn: $options.baseArea)
            Toggle("Range and density points (Auto stays Auto)", isOn: $options.inversion)
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("Tone").font(.subheadline).foregroundStyle(.secondary)
            Toggle("Exposure, contrast, highlights and shadows", isOn: $options.exposure)
            Toggle("White balance", isOn: $options.whiteBalance)
            Toggle("Paper / base curve", isOn: $options.paper)
            Toggle("Levels", isOn: $options.levels)
            Toggle("Curves", isOn: $options.curves)
            Toggle("Saturation and vibrance", isOn: $options.presence)
            Toggle("Colour mixer", isOn: $options.colorMix)
            Toggle("Black & white", isOn: $options.blackWhite)
            Toggle("Sharpening, noise reduction, colour fringes and film grain", isOn: $options.sharpen)
            Toggle("Layers (gradient and radial masks)", isOn: $options.layers)
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("Shooting data").font(.subheadline).foregroundStyle(.secondary)
            Toggle("Lens, aperture, shutter, focal length", isOn: $options.shootingData)
        }
    }
}

struct SavePresetSheet: View {
    @Environment(AppModel.self) private var model
    @State private var name = ""
    @State private var options = AppModel.PasteOptions.presetDefaults

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save Settings as Preset").font(.headline)
            TextField("Preset name, e.g. Ektar 100", text: $name)
                .textFieldStyle(.roundedBorder)
            Text("Saves this frame's settings. Applying the preset pastes only the groups ticked below. Spots are never included.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            PasteOptionsForm(options: $options)

            if model.devPresets.contains(where: { $0.name == name.trimmingCharacters(in: .whitespaces) }) {
                Text("A preset with this name exists and will be replaced.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Button("Cancel", role: .cancel) { model.isSavePresetSheetShown = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save Preset") { model.saveDevPreset(named: name, options: options) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 420)
    }
}
