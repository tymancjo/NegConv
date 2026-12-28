import SwiftUI

/// Inspector: local adjustment layers (graduated, radial and whole-picture masks, limited by brightness and colour).
struct LayersSection: View {
    @Environment(AppModel.self) private var model
    @AppStorage("layerCurveExpanded") private var curveExpanded = false

    var body: some View {

        InspectorGroup {
            HStack {
                ViewThatFits(in: .horizontal) {
                    addButtons.labelStyle(.titleAndIcon)
                    addButtons.labelStyle(.titleOnly)
                }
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

            ForEach(model.open.layers) { layer in
                row(layer)
            }

            if let i = model.selectedLayerIndex {
                editor(i)
            }
        } header: {
            InspectorHeader("Layers")
        } footer: {
            Text("Local exposure and colour, like burning, dodging and filtering under the enlarger. Applied in linear light before the paper curve, so burned-in skies roll off naturally. Highlights and Shadows add to the global sliders; the layer curve comes after the global curves, and its end points work as black and white levels. Brightness and Colour narrow the mask, for example to the dark parts of a gradient; they are measured before any layer, so a layer never moves its own mask. M shows the mask.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!model.open.isRenderable)
    }

    private var addButtons: some View {
        HStack {
            Button { model.addLayer(.linear) } label: {
                Label("Gradient", systemImage: LayerMask.Kind.linear.symbol)
            }
            .help("Graduated filter: full effect at ●, fading out by ○")
            Button { model.addLayer(.radial) } label: {
                Label("Radial", systemImage: LayerMask.Kind.radial.symbol)
            }
            .help("Elliptical mask with a soft edge")
            Button { model.addLayer(.full) } label: {
                Label("Full", systemImage: LayerMask.Kind.full.symbol)
            }
            .help("The whole picture, to be narrowed by brightness or colour")
        }
        .fixedSize()
    }

    private func row(_ layer: AdjustLayer) -> some View {
        let selected = layer.id == model.selectedLayerID
        return HStack(spacing: 8) {
            Toggle("", isOn: Binding(
                get: { layer.enabled },
                set: { on in
                    if let i = model.open.layers.firstIndex(where: { $0.id == layer.id }) {
                        model.open.layers[i].enabled = on
                    }
                }))
                .labelsHidden()
                .toggleStyle(.checkbox)
                .labeledContentStyle(.automatic)      // box in front of its title
            Image(systemName: layer.mask.kind.symbol)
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
        if l.mask.hasRanges { parts.append("Range") }
        if l.exposureEV != 0 { parts.append(String(format: "%+.2f EV", l.exposureEV)) }
        if l.hasTone { parts.append("Tone") }
        if !l.curves.isIdentity { parts.append("Curve") }
        if l.temperature != 0 || l.tint != 0 { parts.append("WB") }
        if l.saturation != 0 { parts.append(String(format: "Sat %+.0f", l.saturation * 100)) }
        return parts.joined(separator: " · ")
    }

    /// By id, not index: the graph may outlive its layer for a moment when that is deleted.
    private func layerCurves(_ id: UUID) -> Binding<Curves> {
        Binding(get: { model.open.layers.first { $0.id == id }?.curves ?? Curves() },
                set: { c in
                    if let i = model.open.layers.firstIndex(where: { $0.id == id }) {
                        model.open.layers[i].curves = c
                    }
                })
    }

    private func invertHelp(_ kind: LayerMask.Kind) -> String {
        switch kind {
        case .linear: "Swap the full-effect and clear ends"
        case .radial: "Adjust outside the ellipse (vignette-style)"
        case .full: "Everything except the chosen brightness and colour"
        }
    }

    @ViewBuilder
    private func editor(_ i: Int) -> some View {
        @Bindable var open = model.open
        let layer = model.open.layers[i]

        InspectorField("Name") { TextField("Name", text: $open.layers[i].name) }
        ValueSlider(title: "Exposure", value: $open.layers[i].exposureEV,
                    range: -3...3, format: "%+.2f EV", defaultValue: 0)
        ValueSlider(title: "Contrast", value: $open.layers[i].contrast,
                    range: -1...1, format: "", scale: 100, defaultValue: 0)
        ValueSlider(title: "Clarity", value: $open.layers[i].clarity,
                    range: -1...1, format: "", scale: 100, defaultValue: 0)
        ValueSlider(title: "Highlights", value: $open.layers[i].highlights,
                    range: -1...1, format: "", scale: 100, defaultValue: 0)
        ValueSlider(title: "Shadows", value: $open.layers[i].shadows,
                    range: -1...1, format: "", scale: 100, defaultValue: 0)
        ValueSlider(title: "Temperature", value: $open.layers[i].temperature,
                    range: -1...1, format: "%+.2f", scale: 100, defaultValue: 0)
        ValueSlider(title: "Tint", value: $open.layers[i].tint,
                    range: -1...1, format: "%+.2f", scale: 100, defaultValue: 0)
        ValueSlider(title: "Saturation", value: $open.layers[i].saturation,
                    range: -1...1, format: "", scale: 100, defaultValue: 0)
        DisclosureGroup(isExpanded: $curveExpanded) {
            CurveControls(curves: layerCurves(layer.id))
                .id(layer.id)
        } label: {
            HStack {
                Text("Curve")
                if !layer.curves.isIdentity {
                    Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                }
            }
        }
        ValueSlider(title: "Opacity", value: $open.layers[i].opacity,
                    range: 0...1, format: "", scale: 100, defaultValue: 1, scaledFormat: "%.0f %%")
        if layer.mask.kind == .radial {
            ValueSlider(title: "Feather", value: $open.layers[i].mask.feather,
                        range: 0...1, format: "", scale: 100, defaultValue: LayerMask().feather,
                        scaledFormat: "%.0f %%")
        }
        MaskRangeControls(mask: $open.layers[i].mask)
        HStack {
            Toggle(layer.mask.kind == .radial ? "Outside" : "Invert",
                   isOn: $open.layers[i].mask.invert)
                .toggleStyle(.checkbox)
                .labeledContentStyle(.automatic)      // box in front of its title
                .disabled(layer.mask.kind == .full && !layer.mask.hasRanges)
                .help(invertHelp(layer.mask.kind))
            Toggle("Show Mask (M)", isOn: Binding(
                get: { model.showMask && model.tool == .mask },
                set: { on in
                    model.showMask = on
                    if on { model.tool = .mask }
                }))
                .toggleStyle(.checkbox)
                .labeledContentStyle(.automatic)      // box in front of its title
            Spacer()
            Button("Reset") {
                model.updateSelectedLayer { l in
                    l.resetAdjustments()
                }
            }
            .disabled(layer.adjustmentsAreDefault && layer.opacity == 1)
        }
    }
}
