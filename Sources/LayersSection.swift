import SwiftUI

/// Inspector: local adjustment layers (graduated and radial masks).
struct LayersSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model

        Section {
            HStack {
                Button { model.addLayer(.linear) } label: {
                    Label("Gradient", systemImage: "square.tophalf.filled")
                }
                .help("Graduated filter: full effect at ●, fading out by ○")
                Button { model.addLayer(.radial) } label: {
                    Label("Radial", systemImage: "circle.dashed.inset.filled")
                }
                .help("Elliptical mask with a soft edge")
                Spacer()
                Menu {
                    Button("Duplicate") { model.duplicateSelectedLayer() }
                    Button("Delete", role: .destructive) { model.deleteSelectedLayer() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(model.selectedLayer == nil)
            }

            ForEach(model.recipe.layers) { layer in
                row(layer)
            }

            if let i = model.selectedLayerIndex {
                editor(i)
            }
        } header: {
            InspectorHeader("Layers")
        } footer: {
            Text("Local exposure and colour, like burning, dodging and filtering under the enlarger. Applied in linear light before the paper curve, so burned-in skies roll off naturally. M shows the mask.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!model.recipe.isRenderable)
    }

    private func row(_ layer: AdjustLayer) -> some View {
        let selected = layer.id == model.selectedLayerID
        return HStack(spacing: 8) {
            Toggle("", isOn: Binding(
                get: { layer.enabled },
                set: { on in
                    if let i = model.recipe.layers.firstIndex(where: { $0.id == layer.id }) {
                        model.recipe.layers[i].enabled = on
                    }
                }))
                .labelsHidden()
                .toggleStyle(.checkbox)
            Image(systemName: layer.mask.kind == .linear ? "square.tophalf.filled" : "circle.dashed.inset.filled")
                .foregroundStyle(.secondary)
            Text(layer.name)
                .lineLimit(1)
            Spacer()
            Text(summary(layer))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3).padding(.horizontal, 6)
        .background(selected ? Color.accentColor.opacity(0.25) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onTapGesture { model.selectLayer(layer.id) }
    }

    private func summary(_ l: AdjustLayer) -> String {
        var parts: [String] = []
        if l.exposureEV != 0 { parts.append(String(format: "%+.2f EV", l.exposureEV)) }
        if l.temperature != 0 || l.tint != 0 { parts.append("WB") }
        if l.saturation != 0 { parts.append(String(format: "Sat %+.0f", l.saturation * 100)) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func editor(_ i: Int) -> some View {
        @Bindable var model = model
        let layer = model.recipe.layers[i]

        TextField("Name", text: $model.recipe.layers[i].name)
        ValueSlider(title: "Exposure", value: $model.recipe.layers[i].exposureEV,
                    range: -3...3, format: "%+.2f EV", defaultValue: 0)
        ValueSlider(title: "Temperature", value: $model.recipe.layers[i].temperature,
                    range: -1...1, format: "%+.2f", scale: 100, defaultValue: 0)
        ValueSlider(title: "Tint", value: $model.recipe.layers[i].tint,
                    range: -1...1, format: "%+.2f", scale: 100, defaultValue: 0)
        ValueSlider(title: "Saturation", value: $model.recipe.layers[i].saturation,
                    range: -1...1, format: "", scale: 100, defaultValue: 0)
        ValueSlider(title: "Opacity", value: $model.recipe.layers[i].opacity,
                    range: 0...1, format: "", scale: 100, defaultValue: 1, scaledFormat: "%.0f %%")
        if layer.mask.kind == .radial {
            ValueSlider(title: "Feather", value: $model.recipe.layers[i].mask.feather,
                        range: 0...1, format: "", scale: 100, defaultValue: LayerMask().feather,
                        scaledFormat: "%.0f %%")
        }
        HStack {
            Toggle(layer.mask.kind == .radial ? "Outside" : "Invert",
                   isOn: $model.recipe.layers[i].mask.invert)
                .toggleStyle(.checkbox)
                .help(layer.mask.kind == .radial ? "Adjust outside the ellipse (vignette-style)"
                                                 : "Swap the full-effect and clear ends")
            Toggle("Show Mask (M)", isOn: Binding(
                get: { model.showMask && model.tool == .mask },
                set: { on in
                    model.showMask = on
                    if on { model.tool = .mask }
                }))
                .toggleStyle(.checkbox)
            Spacer()
            Button("Reset") {
                model.updateSelectedLayer { l in
                    l.exposureEV = 0; l.temperature = 0; l.tint = 0; l.saturation = 0; l.opacity = 1
                }
            }
            .disabled(layer.adjustmentsAreDefault && layer.opacity == 1)
        }
    }
}
