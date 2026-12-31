import SwiftUI
import simd

struct InspectorView: View {
    @Environment(AppModel.self) private var model

    @AppStorage(TopHistogram.storageKey) private var showHistogram = false

    var body: some View {
        // GeometryReader: its size doesn't depend on its content, so a changed number in a slider
        // row doesn't make the window measure the whole inspector again.
        GeometryReader { _ in
            VStack(spacing: 0) {
                if showHistogram { TopHistogram() }
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        SourceModeSection()
                        RawDecodeSection()
                        RawVersionNote()
                        GeometrySection()
                        if !model.open.isPositive {
                            InversionSection().inspectorTint(InspectorTint.inversion)
                            RollSection().inspectorTint(InspectorTint.inversion)
                        }
                        ReferenceSection()
                        ExposureSection().inspectorTint(InspectorTint.exposure)
                        LayersSection().inspectorTint(InspectorTint.layers)
                        PaperSection().inspectorTint(InspectorTint.tone)
                        LevelsSection().inspectorTint(InspectorTint.tone)
                        CurvesSection().inspectorTint(InspectorTint.tone)
                        if model.open.isPositive {
                            BlackWhiteSection().inspectorTint(InspectorTint.color)
                        }
                        if !model.open.isBlackWhite {
                            ColorMixSection().inspectorTint(InspectorTint.color)
                            PresenceSection().inspectorTint(InspectorTint.color)
                        }
                        if model.open.isPositive {
                            LensSection().inspectorTint(InspectorTint.detail)
                            NoiseReductionSection().inspectorTint(InspectorTint.detail)
                        }
                        SharpenSection().inspectorTint(InspectorTint.detail)
                        if model.open.isPositive {
                            GrainSection().inspectorTint(InspectorTint.detail)
                        }
                        SpotSection().inspectorTint(InspectorTint.detail)
                        ShootingDataSection()
                        ScanInfoSection()
                    }
                    .padding(14)
                    .labeledContentStyle(InspectorRowStyle())
                    }
            }
        }
    }
}

/// Histogram above the inspector (View ▸ Histogram Above Inspector). Off by default: the Curves graph
/// shows one too.
struct TopHistogram: View {
    static let storageKey = "NegConv.topHistogram"
    @Environment(AppModel.self) private var model

    var body: some View {
        HistogramView(histogram: model.histogram)
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 2)
    }
}

struct TopHistogramToggle: View {
    @AppStorage(TopHistogram.storageKey) private var enabled = false
    var body: some View {
        Toggle("Histogram Above Inspector", isOn: $enabled)
    }
}

// MARK: - Geometry

struct GeometrySection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        InspectorGroup("Geometry") {
            HStack {
                Button { model.rotateCounterClockwise() } label: { Image(systemName: "rotate.left") }
                    .help("Rotate left (⌘[)")
                Button { model.rotateClockwise() } label: { Image(systemName: "rotate.right") }
                    .help("Rotate right (⌘])")
                Toggle("Flip", isOn: Binding(get: { model.open.geometry.flipHorizontal },
                                             set: { _ in model.toggleFlip() }))
                    .toggleStyle(.button)
                Spacer()
                Toggle("Crop", isOn: Binding(get: { model.tool == .crop },
                                             set: { model.tool = $0 ? .crop : .none }))
                    .toggleStyle(.button)
            }
            HStack {
                Text("Straighten")
                Spacer()
                Toggle(isOn: Binding(get: { model.tool == .straighten },
                                     set: { model.tool = $0 ? .straighten : .none })) {
                    Label("Draw Line", systemImage: "level")
                }
                .toggleStyle(.button)
                .help("Draw along a horizon or vertical edge (L)")
                Button("0°") { model.setStraighten(0) }
                    .help("Reset straighten")
            }
            ValueSlider(title: "Angle",
                        value: Binding(get: { model.open.geometry.straighten },
                                       set: { model.setStraighten($0) }),
                        range: -10...10, format: "%+.2f°")
            LabeledContent("Rotation", value: "\(model.open.geometry.quarterTurns * 90)°")
            if let size = model.outputPixelSize {
                LabeledContent("Output", value: "\(Int(size.width)) × \(Int(size.height)) px")
            }
            HStack {
                Button("Reset Crop") { model.resetCrop() }
                Button("Reset Geometry") { model.resetGeometry() }
            }
        }
    }
}

// MARK: - Scan info

struct ScanInfoSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        InspectorGroup("Scan Info") {
            if let p = model.preview {
                LabeledContent(model.open.isPositive ? "Camera" : "Scan camera", value: p.camera)
                if model.open.isPositive {
                    LabeledContent("As-shot WB", value: String(format: "%.0f K · %+.0f",
                                                               p.asShotTemperature, p.asShotTint))
                }
                LabeledContent(Panorama.isPanorama(p.url) ? "Panorama" : "Sensor",
                               value: "\(Int(p.nativeSize.width)) × \(Int(p.nativeSize.height))")
                LabeledContent("Preview",
                               value: "\(Int(p.image.extent.width)) × \(Int(p.image.extent.height)) (×\(String(format: "%.2f", Double(p.scale))))")
                LabeledContent("Decode time", value: String(format: "%.0f ms", p.seconds * 1000))
            } else {
                Text("No image").foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Exposure & white balance

struct ExposureSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var open = model.open

        InspectorGroup {
            if model.open.isPositive {
                Button { model.smartAuto() } label: {
                    Label(model.isSmartAutoRunning ? "Looking at the Photo…" : "Smart Auto", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
                }
                .disabled(!model.canSmartAuto)
                .help("A starting point for this photo (⌘U): sets Exposure, Highlights, Shadows and the black and white levels. ⌘Z takes it back.")
            }
            ValueSlider(title: "Exposure", value: $open.tone.exposureEV,
                        range: -3...3, format: "%+.2f EV")
            ValueSlider(title: "Contrast", value: $open.tone.contrast,
                        range: -1...1, format: "%+.0f", scale: 100)
            ValueSlider(title: "Clarity", value: $open.tone.clarity,
                        range: -1...1, format: "%+.0f", scale: 100)
                .help("Local contrast: brings out branches, ridges and clouds without changing the overall brightness. Below 0 it softens them.")
            ValueSlider(title: "Highlights", value: $open.tone.highlights,
                        range: -1...1, format: "%+.0f", scale: 100)
            ValueSlider(title: "Shadows", value: $open.tone.shadows,
                        range: -1...1, format: "%+.0f", scale: 100)
            if model.open.isPositive, model.open.raisesShadows {
                Picker("Shadow lift", selection: $open.shadowStyle) {
                    ForEach(ShadowStyle.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .help("Smart opens even deep blacks (up to about 5 EV) and removes noise and stray light where it lifts. Classic is how Shadows worked before 1.6; photos edited then stay on it.")
            }

            HStack {
                Text("White Balance")
                Spacer()
                Toggle(isOn: Binding(get: { model.tool == .whiteBalance },
                                     set: { model.tool = $0 ? .whiteBalance : .none })) {
                    Label("Pick Neutral", systemImage: "eyedropper.halffull")
                }
                .toggleStyle(.button)
                .help("Click something that should be neutral grey")
            }
            ValueSlider(title: "Temperature", value: $open.tone.temperature,
                        range: -1...1, format: "%+.2f", scale: 100)
            ValueSlider(title: "Tint", value: $open.tone.tint,
                        range: -1...1, format: "%+.2f", scale: 100)

            HStack {
                Spacer()
                Button("Reset Exposure & WB") { model.resetExposureWB() }
            }
        } header: {
            InspectorHeader("Exposure & White Balance")
        } footer: {
            Text(model.open.isWide
                 ? "Linear-light gain, applied before the base curve. Highlights at −100 brings everything the sensor recorded back below white, at any exposure; raised Shadows open even deep blacks and clean their noise. Both judge local brightness, so texture inside a sky or shadow keeps its contrast. Temperature and Tint here are fine trims on top of the RAW white balance above."
                 : model.open.isPositive
                 ? "Linear-light gain, applied before the base curve. Highlights / Shadows shift bright / dark areas by up to ±1.5 EV, judged on local brightness, so texture inside a sky or shadow keeps its contrast. Temperature and Tint here are fine trims on top of the RAW white balance above."
                 : "Linear-light gain, applied before the paper curve. Highlights / Shadows shift bright / dark areas by up to ±1.5 EV, judged on local brightness, so texture inside a sky or shadow keeps its contrast.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!model.open.isRenderable)
    }
}

// MARK: - Levels

struct LevelsSection: View {
    @Environment(AppModel.self) private var model
    @State private var levelsChannel = 0     // 0 = RGB master, 1…3 = R, G, B

    var body: some View {

        InspectorGroup {
            Picker("Channel", selection: $levelsChannel) {
                Text("RGB").tag(0)
                Text("R").tag(1)
                Text("G").tag(2)
                Text("B").tag(3)
            }
            .pickerStyle(.segmented)

            let binding = levelsBinding(levelsChannel)
            ValueSlider(title: "Black", value: binding.black, range: -0.2...0.6, format: "%.3f")
            ValueSlider(title: "Midtone", value: binding.gamma, range: 0.3...3.0, format: "%.2f", defaultValue: 1)
            ValueSlider(title: "White", value: binding.white, range: 0.4...1.5, format: "%.3f", defaultValue: 1)

            HStack {
                Text("Auto RGB").foregroundStyle(.secondary).fixedSize()
                Button("Black") { model.autoMasterLevels(white: false) }
                    .help("RGB black so the darkest colour channel just reaches black (0.05 % of pixels).")
                Button("White") { model.autoMasterLevels(black: false) }
                    .help("RGB white so the brightest colour channel just stays below clipping (0.05 % of pixels).")
                Button("Both") { model.autoMasterLevels() }
                    .help("Auto black and white together. Midtone unchanged.")
                Spacer()
                Button("Reset") { model.open.levels = Levels() }
                    .help("Reset all levels")
            }
        } header: {
            InspectorHeader("Levels")
        } footer: {
            Text("After the paper curve, on γ 2.2 values; per-channel levels first, then RGB.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!model.open.isRenderable)
    }

    private func levelsBinding(_ ch: Int) -> Binding<ChannelLevels> {
        Binding(
            get: {
                let l = model.open.levels
                return [l.master, l.red, l.green, l.blue][ch]
            },
            set: { v in
                switch ch {
                case 1: model.open.levels.red = v
                case 2: model.open.levels.green = v
                case 3: model.open.levels.blue = v
                default: model.open.levels.master = v
                }
            })
    }
}

// MARK: - RAW decode (per roll)

struct RawDecodeSection: View {
    @Environment(AppModel.self) private var model
    @AppStorage("rawDecodeExpanded") private var expanded = false

    var body: some View {
        if model.open.isPositive { positiveBody } else { negativeBody }
    }

    /// Digital frame: the camera's as-shot white balance, adjustable per frame in Kelvin.
    @ViewBuilder private var positiveBody: some View {
        @Bindable var model = model
        let wb = model.effectiveRawWhiteBalance
        InspectorGroup {
            DisclosureGroup(isExpanded: $expanded) {
                ValueSlider(title: "Temperature",
                            value: Binding(get: { wb?.temperature ?? 5500 },
                                           set: { model.setRawWhiteBalance(temperature: $0) }),
                            range: 2000...12000, format: "%.0f K",
                            defaultValue: model.asShotWhiteBalance?.temperature ?? 5500)
                ValueSlider(title: "Tint",
                            value: Binding(get: { wb?.tint ?? 0 },
                                           set: { model.setRawWhiteBalance(tint: $0) }),
                            range: -150...150, format: "%+.0f",
                            defaultValue: model.asShotWhiteBalance?.tint ?? 0)
                HStack {
                    Menu("Preset") {
                        ForEach(Self.presets, id: \.0) { p in
                            Button("\(p.0) (\(Int(p.1)) K)") { model.setRawWhiteBalance(temperature: p.1, tint: 0) }
                        }
                    }
                    .fixedSize()
                    Spacer()
                    Button("As Shot") { model.resetRawWhiteBalanceToAsShot() }
                        .disabled(model.open.rawWhiteBalance == nil)
                }
                .disabled(wb == nil)
                Toggle("Compare: Apple default decode", isOn: $model.compareAppleDefault)
                    .toggleStyle(InspectorSwitchStyle())
                    .disabled(model.selection.map(Panorama.isPanorama) == true)
            } label: {
                HStack {
                    Text("RAW White Balance")
                    Spacer()
                    Text(wb.map { String(format: "%.0f K · %+.0f%@", $0.temperature, $0.tint,
                                         model.open.rawWhiteBalance == nil ? " · as shot" : "") } ?? "—")
                        .font(.caption).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            if expanded {
                Text("Digital photo: linear decode with the camera's white balance, applied in the RAW decoder (camera space). Each frame keeps its own.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    static let presets: [(String, Float)] = [
        ("Tungsten", 3200), ("Fluorescent", 4000), ("Daylight", 5500),
        ("Flash", 5900), ("Cloudy", 6500), ("Shade", 7500)
    ]

    @ViewBuilder private var negativeBody: some View {
        @Bindable var model = model

        InspectorGroup {
            DisclosureGroup(isExpanded: $expanded) {
                ValueSlider(title: "Temperature", value: $model.rollDecode.temperature,
                            range: 2000...10000, format: "%.0f K", defaultValue: 5500)
                ValueSlider(title: "Tint", value: $model.rollDecode.tint,
                            range: -150...150, format: "%+.0f")
                ValueSlider(title: "Exposure", value: $model.rollDecode.exposureEV,
                            range: -3...3, format: "%+.2f EV")
                HStack {
                    Button {
                        model.neutraliseBase()
                    } label: {
                        Label("Neutralise Base", systemImage: "circle.lefthalf.filled")
                    }
                    .disabled(model.isNeutralising || model.baseSampleSource == nil)
                    .help("Set Temperature and Tint so the sampled film base decodes grey. Cleaner blue channel in dense areas (skies). Uses this frame's base sample, else the roll base. Re-run Analyse Roll afterwards.")
                    if model.isNeutralising { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Reset Decode Settings") { model.rollDecode = DecodeSettings(rawVersion: model.rollDecode.rawVersion) }
                }
                Toggle("Compare: Apple default decode", isOn: $model.compareAppleDefault)
                    .toggleStyle(InspectorSwitchStyle())
                    .disabled(model.selection.map(Panorama.isPanorama) == true)
            } label: {
                HStack {
                    Text("RAW Decode — fixed per roll")
                    Spacer()
                    Text(String(format: "%.0f K · %+.0f · %+.2f EV",
                                model.rollDecode.temperature, model.rollDecode.tint,
                                model.rollDecode.exposureEV))
                        .font(.caption).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            if expanded {
                Text(model.open.inversion.standalone
                     ? "This is a Single frame: it uses a fixed decode (5500 K) and ignores these roll settings."
                     : "Linear decode, no tone curve, sharpening or noise reduction. Keep it fixed for the roll. Neutralise Base first: a grey base at decode keeps the blue channel clean.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Paper

struct PaperSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var open = model.open
        let paper = model.open.paper

        InspectorGroup {
            Toggle(model.open.isPositive ? "Base curve" : "Print on paper", isOn: $open.paper.enabled)
                .toggleStyle(InspectorSwitchStyle())

            Group {
                if model.open.isPositive {
                    Picker("Base", selection: curveBinding) {
                        ForEach(BaseCurve.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)

                    Picker("Colour space", selection: $open.toneSpace) {
                        ForEach(InversionSpace.allCases.reversed()) { Text($0.label).tag($0) }
                    }
                    .help("Rec. 2020: wide gamut, stronger highlight recovery, and colours fitted softly into the export's colour space. sRGB is how NegConv worked before 1.5; photos edited then stay on it.")
                    if model.otherToneSpaceCount > 0 {
                        Button("Use for Whole Roll (\(model.otherToneSpaceCount) other frames)") { model.useToneSpaceForRoll() }
                            .help("Switch every positive frame of the roll to this colour space. Edited frames change their look.")
                    }
                }

                PaperCurveView(paper: paper)
                    .frame(height: 96)

                if paper.curve == .agx {
                    Picker("Look", selection: $open.paper.look) {
                        ForEach(AgXLook.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                } else {
                    filmicControls
                }

                HStack {
                    Text(paper.curve == .agx
                         ? String(format: "Input white → %.0f %%   ·   +6.5 EV → white",
                                  Double(paper.map(1) * 100))
                         : String(format: "Input white → %.0f %%   ·   black %.1f %%",
                                  Double(paper.map(1) * 100), Double(expf(paper.lnBlack) * 100)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset") {
                        model.open.paper = resetPaper
                    }
                    .disabled(paper == resetPaper)
                }
            }
            .disabled(!paper.enabled)
        } header: {
            InspectorHeader(model.open.isPositive ? "Base Curve" : "Paper")
        } footer: {
            if model.open.isPositive && paper.curve == .agx {
                Text("AgX (as in Blender): colours are pulled slightly toward each other before a log curve, so very bright, saturated areas fade smoothly to white instead of shifting hue or clipping per channel. Softer, film-like highlights; Punchy adds contrast and saturation, Golden a warm print look. Set brightness with Exposure.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if model.open.isPositive && paper.curve == .slide {
                Text("Like slide film: steep middle tones, deep blacks and slightly stronger colours. It holds less range than Standard, so expose for the bright or for the dark parts. Same controls as Paper.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if model.open.isPositive {
                Text("The default look of a digital frame: a filmic curve on the linear RAW decode (contrast pivots on mid-grey, soft highlight roll-off and toe). Same controls as Paper.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
            Text("A print curve after exposure & white balance, before levels: contrast pivots on mid-grey, highlights roll into paper white instead of clipping, shadows into the paper's black (glossy deep, matte lifted). Set brightness with Exposure.")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .disabled(!model.open.isRenderable)
    }

    /// Grade presets, surface menu and sliders of the filmic / paper curve.
    @ViewBuilder private var filmicControls: some View {
        @Bindable var open = model.open
                HStack(spacing: 6) {
                    Text("Grade").foregroundStyle(.secondary)
                    presetButton("Soft", Paper.soft.grade)
                    presetButton("Normal", Paper.normal.grade)
                    presetButton("Hard", Paper.hard.grade)
                    Spacer()
                    Menu("Surface") {
                        Button("Glossy (D 2.05)") { model.open.paper.blackDensity = 2.05 }
                        Button("Satin (D 1.85)") { model.open.paper.blackDensity = 1.85 }
                        Button("Matte (D 1.60)") { model.open.paper.blackDensity = 1.60 }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                .controlSize(.small)

                ValueSlider(title: "Contrast (grade)", value: $open.paper.grade,
                            range: 0.6...2.4, format: "%.2f", defaultValue: Paper().grade)
                ValueSlider(title: "Paper black", value: $open.paper.blackDensity,
                            range: 1.2...3.0, format: "D %.2f", defaultValue: Paper().blackDensity)
                ValueSlider(title: "Highlight roll-off", value: $open.paper.shoulder,
                            range: 0.05...0.8, format: "%.2f", defaultValue: Paper().shoulder)
                ValueSlider(title: "Shadow roll-off", value: $open.paper.toe,
                            range: 0.1...1.5, format: "%.2f", defaultValue: Paper().toe)
    }

    /// Switching the base curve starts from that curve's default look (input offset included).
    private var curveBinding: Binding<BaseCurve> {
        Binding(get: { model.open.paper.curve },
                set: { c in
                    guard c != model.open.paper.curve else { return }
                    model.open.paper = .base(c)
                })
    }

    /// Reset target: the digital base curve (or AgX, keeping its look) for positives, the
    /// default print otherwise.
    private var resetPaper: Paper {
        let p = model.open.paper
        guard model.open.isPositive else { return Paper(enabled: p.enabled) }
        if p.curve == .agx { var a = Paper.agx; a.look = p.look; a.enabled = p.enabled; return a }
        return .base(p.curve)
    }

    private func presetButton(_ title: String, _ grade: Float) -> some View {
        Button(title) { model.open.paper.grade = grade }
            .buttonStyle(.bordered)
            .tint(abs(model.open.paper.grade - grade) < 0.005 ? .accentColor : nil)
    }
}

/// Tone curve of the paper stage, drawn in γ 2.2 (perceptual) coordinates: input → output,
/// with the identity diagonal for reference.
struct PaperCurveView: View {
    let paper: Paper

    var body: some View {
        Canvas { ctx, size in
            let r = CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
            ctx.stroke(Path(roundedRect: r, cornerRadius: 3), with: .color(.secondary.opacity(0.35)), lineWidth: 0.5)
            for f in [0.25, 0.5, 0.75] {
                var g = Path()
                g.move(to: CGPoint(x: r.minX + f * r.width, y: r.minY))
                g.addLine(to: CGPoint(x: r.minX + f * r.width, y: r.maxY))
                g.move(to: CGPoint(x: r.minX, y: r.minY + f * r.height))
                g.addLine(to: CGPoint(x: r.maxX, y: r.minY + f * r.height))
                ctx.stroke(g, with: .color(.secondary.opacity(0.15)), lineWidth: 0.5)
            }
            var diag = Path()
            diag.move(to: CGPoint(x: r.minX, y: r.maxY))
            diag.addLine(to: CGPoint(x: r.maxX, y: r.minY))
            ctx.stroke(diag, with: .color(.secondary.opacity(0.4)), style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))

            var curve = Path()
            let n = 96
            for i in 0...n {
                let e = Float(i) / Float(n)                       // γ-encoded input
                let out = powf(max(paper.map(powf(e, 2.2)), 0), 1 / 2.2)
                let p = CGPoint(x: r.minX + CGFloat(e) * r.width,
                                y: r.maxY - CGFloat(min(out, 1)) * r.height)
                if i == 0 { curve.move(to: p) } else { curve.addLine(to: p) }
            }
            ctx.stroke(curve, with: .color(.accentColor), lineWidth: 1.5)
        }
        .opacity(paper.enabled ? 1 : 0.4)
        .accessibilityLabel("Paper tone curve")
    }
}

// MARK: - Presence

struct PresenceSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var open = model.open

        InspectorGroup {
            ValueSlider(title: "Vibrance", value: $open.presence.vibrance,
                        range: -1...1, format: "", scale: 100)
            ValueSlider(title: "Saturation", value: $open.presence.saturation,
                        range: -1...1, format: "", scale: 100)
            HStack {
                Spacer()
                Button("Reset") { model.open.presence = Presence() }
                    .disabled(model.open.presence.isIdentity)
            }
        } header: {
            InspectorHeader("Presence")
        } footer: {
            Text("Colour intensity in OkLab: brightness stays put. Vibrance favours muted colours and protects skin tones; Saturation −100 gives black & white.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!model.open.isRenderable)
    }
}

// MARK: - Lens (positive frames)

struct LensSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var open = model.open

        InspectorGroup {
            Toggle("Remove colour fringes", isOn: $open.removeFringes)
                .toggleStyle(InspectorSwitchStyle())
            if model.open.removeFringes, model.preview?.fringesFound == false {
                Label("No fringes to correct in this photo", systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            InspectorHeader("Lens")
        } footer: {
            Text("Removes red and blue lines along edges, which some lenses draw away from their centre. The lens is measured in the photo itself, also when it is shifted; the first time takes a few seconds. Digital frames only.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Noise reduction (positive frames)

struct NoiseReductionSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var open = model.open

        InspectorGroup {
            ValueSlider(title: "Luminance", value: $open.denoise.luminance,
                        range: 0...1, format: "%.0f", scale: 100, defaultValue: 0)
            ValueSlider(title: "Colour", value: $open.denoise.color,
                        range: 0...1, format: "%.0f", scale: 100, defaultValue: 0)
            HStack {
                if !model.open.denoise.isIdentity && !model.actualSize {
                    Label("Judge at 1:1 (Z or loupe)", systemImage: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reset") { model.open.denoise = Denoise() }
                    .disabled(model.open.denoise.isIdentity)
            }
        } header: {
            InspectorHeader("Noise Reduction")
        } footer: {
            Text("Apple's RAW noise reduction, applied while decoding (each change re-decodes). Colour cleans blotches in dark areas with little loss of detail; Luminance smooths fine noise but softens texture. Digital frames only.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Film grain (positive frames)

struct GrainSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var open = model.open

        InspectorGroup {
            Toggle("Film grain", isOn: $open.grain.enabled)
                .toggleStyle(InspectorSwitchStyle())
            Group {
                Picker("Film size", selection: $open.grain.size) {
                    ForEach(Grain.Size.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                ValueSlider(title: "Strength", value: $open.grain.amount,
                            range: Grain.amountRange, format: "", scale: 100, defaultValue: 1,
                            scaledFormat: "%.0f %%")
            }
            .disabled(!model.open.grain.enabled)
            HStack {
                if !model.open.grain.isIdentity && !model.actualSize {
                    Label("Judge at 1:1 (Z or loupe)", systemImage: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reset") { model.open.grain = Grain() }
                    .disabled(model.open.grain == Grain())
            }
        } header: {
            InspectorHeader("Film Grain")
        } footer: {
            Text("Generated grain, measured on Ektar 100 scans: 100 % is its real strength. 35 mm shows it larger than 645. Strongest in the midtones, gone in black and white, one layer for black & white pictures. Digital frames only.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Sharpen

struct SharpenSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var open = model.open

        InspectorGroup {
            ValueSlider(title: "Amount", value: $open.sharpen.amount,
                        range: 0...3, format: "", scale: 100, defaultValue: 0,
                        scaledFormat: "%.0f %%")
            ValueSlider(title: "Radius", value: $open.sharpen.radius,
                        range: Sharpen.radiusRange, format: "%.1f px", defaultValue: Sharpen().radius)
            ValueSlider(title: "Threshold", value: $open.sharpen.threshold,
                        range: 0...20, format: "%.0f", defaultValue: Sharpen().threshold)
            HStack {
                if model.open.sharpen.amount > 0 && !model.actualSize {
                    Label("Judge at 1:1 (Z or loupe)", systemImage: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reset") { model.open.sharpen = Sharpen() }
                    .disabled(model.open.sharpen == Sharpen())
            }
        } header: {
            InspectorHeader("Sharpen")
        } footer: {
            Text("Luminance-only unsharp mask on the finished tones. Radius is in full-resolution pixels (≈ 0.6–1 for D810, 0.8–1.2 for D750). Threshold leaves grain and smooth areas alone; raise it if grain gets gritty.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!model.open.isRenderable)
    }
}

// MARK: - Colour mixer

struct ColorMixSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var open = model.open
        let band = model.selectedColorBand
        let i = band.rawValue

        InspectorGroup {
            HStack(spacing: 6) {
                ForEach(ColorMix.Band.allCases) { b in
                    Button {
                        model.selectedColorBand = b
                    } label: {
                        Circle()
                            .fill(Color(hue: b.centre / 360, saturation: 0.85, brightness: 0.9))
                            .frame(width: 18, height: 18)
                            .overlay(Circle().stroke(b == band ? Color.primary : .clear, lineWidth: 2).padding(-3))
                            .overlay(alignment: .bottomTrailing) {
                                if model.open.color.isModified(b) {
                                    Circle().fill(Color.primary).frame(width: 5, height: 5).offset(x: 3, y: 3)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .help(b.name)
                }
                Spacer()
                Toggle(isOn: Binding(get: { model.tool == .colorPick },
                                     set: { model.tool = $0 ? .colorPick : .none })) {
                    Image(systemName: "eyedropper")
                }
                .toggleStyle(.button)
                .help("Click a colour in the image to select its band")
            }
            .padding(.vertical, 2)

            HStack {
                Text(band.name).fontWeight(.medium)
                if let h = model.lastPickedHue, ColorMix.Band.nearest(to: h) == band {
                    Text(String(format: "picked %.0f°", h)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reset \(band.name)") { model.open.color.reset(band) }
                    .disabled(!model.open.color.isModified(band))
            }

            VStack(alignment: .leading, spacing: 2) {
                ValueSlider(title: "Hue", value: $open.color.hue[i], range: -30...30, format: "%+.1f°")
                // Where the hue goes: left end = slider at −30°, right end = +30°.
                LinearGradient(colors: stride(from: -30.0, through: 30.0, by: 10).map {
                    Color(hue: ((band.centre + $0 + 360).truncatingRemainder(dividingBy: 360)) / 360,
                          saturation: 0.75, brightness: 0.9)
                }, startPoint: .leading, endPoint: .trailing)
                .frame(height: 4)
                .clipShape(Capsule())
            }
            ValueSlider(title: "Saturation", value: $open.color.saturation[i],
                        range: -1...1, format: "", scale: 100)
            ValueSlider(title: "Luminance", value: $open.color.luminance[i],
                        range: -1...1, format: "", scale: 100)

            HStack {
                Spacer()
                Button("Reset All Colours") { model.open.color = ColorMix() }
                    .disabled(model.open.color.isIdentity)
            }
        } header: {
            InspectorHeader("Colour Mixer")
        } footer: {
            Text("Per-colour hue, saturation and luminance. Neutral greys are protected. For a greener sky: pick Blue, move Hue left (towards aqua).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!model.open.isRenderable)
    }
}

// MARK: - Spots

struct SpotSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        InspectorGroup {
            HStack {
                Toggle(isOn: Binding(get: { model.tool == .spot },
                                     set: { model.tool = $0 ? .spot : .none })) {
                    Label("Remove Spots", systemImage: "bandage")
                }
                .toggleStyle(.button)
                .help("Q — click specks on the image")
                Spacer()
                Text("\(model.open.spots.count) spot\(model.open.spots.count == 1 ? "" : "s")")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            HStack(spacing: 8) {
                Text("Size").foregroundStyle(.secondary)
                Slider(value: Binding(get: { log2(Double(model.brushRadius)) },
                                      set: { model.brushRadius = CGFloat(pow(2, $0)) }),
                       in: log2(0.0008)...log2(0.05))
                Text(String(format: "%.0f px", Double(model.brushRadius)
                            * Double(model.preview.map { max($0.nativeSize.width, $0.nativeSize.height) } ?? 7360)))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
            HStack {
                Button("Re-pick Source") { model.reAutoSourceSelected() }
                    .disabled(model.selectedSpotID == nil)
                Button("Delete") { model.deleteSelectedSpot() }
                    .disabled(model.selectedSpotID == nil)
                Spacer()
                Button("Clear All", role: .destructive) { model.clearSpots() }
                    .disabled(model.open.spots.isEmpty)
            }
        } header: {
            InspectorHeader("Spot Removal")
        } footer: {
            Text("Each spot copies a nearby patch (picked automatically by matching texture and brightness) with a soft edge. Spots stay attached to the film when you rotate or re-crop. Size shown as radius in full-resolution pixels.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!model.open.isRenderable)
    }
}

// MARK: - Inversion

struct InversionSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        @Bindable var open = model.open
        let inv = model.open.inversion

        InspectorGroup {
            Toggle("Single frame", isOn: Binding(get: { inv.standalone }, set: { model.setStandalone($0) }))
                .toggleStyle(InspectorSwitchStyle())
                .disabled(model.selection == nil)
                .help("Convert this frame on its own: no roll base, roll analysis or roll decode settings. No base sample needed; crop out the rebate first.")
            HStack {
                Toggle(isOn: Binding(get: { model.tool == .sampleBase },
                                     set: { model.tool = $0 ? .sampleBase : .none })) {
                    Label("Sample Base", systemImage: "eyedropper")
                }
                .toggleStyle(.button)
                Spacer()
                Toggle("Negative", isOn: $model.showNegative).toggleStyle(.button)
            }

            if let base = inv.base {
                LabeledContent("Film base") {
                    HStack(spacing: 6) {
                        Text(rgb(base, "%.3f")).monospacedDigit()
                        RoundedRectangle(cornerRadius: 3)
                            .fill(swatch(base))
                            .frame(width: 18, height: 12)
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(.secondary, lineWidth: 0.5))
                    }
                }
                HStack {
                    Text(baseSource).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if inv.baseRect != nil, !model.isRollBaseFrame, !inv.standalone {
                        Button("Use for Whole Roll") { model.useBaseForRoll() }
                            .help("Frames without their own base sample use this one")
                    }
                    if inv.baseRect != nil {
                        if model.rollBase != nil && !model.isRollBaseFrame && !inv.standalone {
                            Button("Use Roll Base") { model.clearBase() }
                                .help("Drop this frame's own sample and use the roll base")
                        } else {
                            Button("Clear", role: .destructive) { model.clearBase() }
                        }
                    }
                }
                ValueSlider(title: "Range", value: $open.inversion.range,
                            range: 1.0...3.0, format: "%.2f D", defaultValue: 2)

                Picker("Colour space", selection: Binding(get: { inv.space },
                                                          set: { model.setInversionSpace($0) })) {
                    ForEach(InversionSpace.allCases.reversed()) { Text($0.label).tag($0) }
                }
                .help("Primaries the negative is inverted in. Rec. 2020 keeps strong reds calm. sRGB is how NegConv worked before; frames edited then stay on it. Exports are not affected: JPEG is always sRGB, TIFF Adobe RGB.")

                Picker("Points", selection: Binding(get: { inv.effectiveSource },
                                                    set: { model.setPointSource($0) })) {
                    ForEach(inv.standalone ? [.frame, .neutral] : PointSource.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .help("Where the automatic black/white points come from")

                HStack {
                    Text(pointsStatus(inv))
                        .font(.caption)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(inv.autoPoints ? Color.green.opacity(0.2) : Color.orange.opacity(0.25),
                                    in: Capsule())
                    Spacer()
                    Button(inv.autoPoints ? "Re-measure" : "Back to Auto") { model.remeasurePoints() }
                        .help("Return to automatic black/white points")
                }
                ForEach(0..<3, id: \.self) { c in
                    channelPoints(c)
                }
            } else if inv.standalone || inv.baseRect != nil || model.rollBase != nil {
                Text("Measuring…").foregroundStyle(.secondary)
            } else {
                Text("Not sampled").foregroundStyle(.secondary)
            }
        } header: {
            InspectorHeader("Inversion")
        } footer: {
            Text("Points — Frame: this frame's 0.3 % / 99.7 % densities (kept within ±0.6 D of the roll's once the roll is analysed). Neutral: finds the greys in this frame and makes them neutral from shadows to highlights. Roll: the whole roll's. Roll colour: colour balance from the roll's greys, fitted to the frame's range so no channel clips — neighbouring frames match. Editing a density slider switches to manual.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var baseSource: String {
        let inv = model.open.inversion
        if inv.standalone { return inv.baseRect == nil ? "Clearest film in the crop" : "This frame" }
        if inv.baseRect == nil, let rb = model.rollBase {
            return "Roll base · from \((rb.frame as NSString).deletingPathExtension)"
        }
        return model.isRollBaseFrame ? "This frame · roll base" : "This frame"
    }

    private func pointsStatus(_ inv: Inversion) -> String {
        guard inv.autoPoints else { return "Manual" }
        if inv.effectiveSource == .neutral {
            guard let t = model.selection.flatMap({ model.neutralTrust[$0] }), t < 0.5 else { return "Auto · neutral" }
            return !inv.standalone && model.openRollAnalysis?.neutral != nil
                ? "Auto · little grey, using roll" : "Auto · little grey, using frame"
        }
        let roll = model.openRollAnalysis
        if inv.pointSource != .frame {
            if roll == nil, model.rollAnalysis != nil { return "Auto · re-analyse the roll, using frame" }
            switch model.rollAnalysisState {
            case .none: return "Auto · roll not analysed, using frame"
            case .stale: return "Auto · roll analysis out of date"
            case .current: break
            }
        } else if model.rollAnalysisState == .current, let roll,
                  PointResolver.isAtLimit((inv.dBlack, inv.dWhite), roll: roll) {
            return "Auto · limited to roll ±\(String(format: "%.1f", PointResolver.frameDeviationLimit)) D"
        }
        return "Auto"
    }

    private func channelPoints(_ c: Int) -> some View {
        let name = ["Red", "Green", "Blue"][c]
        let tint: Color = [.red, .green, .blue][c]
        let inv = model.open.inversion
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle().fill(tint).frame(width: 8, height: 8)
                Text(name).fontWeight(.medium)
            }
            densityRow("Black", value: inv.dBlack[c], range: 0...1.5) {
                model.setDensityPoint(white: false, channel: c, value: $0)
            }
            densityRow("White", value: inv.dWhite[c], range: 0.3...3.0) {
                model.setDensityPoint(white: true, channel: c, value: $0)
            }
        }
        .tint(tint)
    }

    /// Full-width slider row: label, slider, value.
    private func densityRow(_ label: String, value: Float, range: ClosedRange<Float>,
                            set: @escaping (Float) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .leading)
            let binding = Binding(get: { value }, set: set)
            PrecisionTrack(value: binding, range: range)
            ScrubValue(value: binding, range: range, text: String(format: "%.3f", Double(value)))
                .font(.callout)
                .frame(minWidth: 46, alignment: .trailing)
        }
    }

    private func rgb(_ v: SIMD3<Float>, _ f: String) -> String {
        "\(String(format: f, Double(v.x)))  \(String(format: f, Double(v.y)))  \(String(format: f, Double(v.z)))"
    }

    /// Rough display swatch: normalise to the brightest channel, then sRGB-ish gamma.
    private func swatch(_ v: SIMD3<Float>) -> Color {
        let m = max(v.max(), 1e-6)
        let g = { (x: Float) in Double(powf(max(x / m, 0), 1 / 2.2)) }
        return Color(red: g(v.x), green: g(v.y), blue: g(v.z))
    }
}

// MARK: - Roll analysis

struct RollSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let cands = model.analysisCandidates()
        InspectorGroup {
            HStack {
                Image(systemName: icon).foregroundStyle(iconColor)
                Text(status)
                Spacer()
            }
            .font(.callout)

            Text(counts(cands)).font(.caption).foregroundStyle(.secondary)

            if model.isAnalysing {
                HStack {
                    ProgressView(value: model.analysisProgress)
                    Button("Cancel") { model.cancelAnalysis() }
                }
            } else {
                HStack {
                    Button(model.rollAnalysis == nil ? "Analyse Roll" : "Re-analyse") { model.analyseRoll() }
                        .disabled(cands.frames.isEmpty)
                    Spacer()
                    if let url = model.selection {
                        Toggle("Exclude frame", isOn: Binding(get: { model.isExcluded(url) },
                                                              set: { _ in model.toggleExcluded(url) }))
                            .toggleStyle(.button)
                            .help("Leave this frame out of the roll analysis (blank frames, test shots)")
                    }
                }
            }

            if let a = model.rollAnalysis {
                let shown = a.inSpace(model.open.inversion.space) ?? a
                LabeledContent("Roll black D", value: rgb(shown.dBlack)).monospacedDigit()
                LabeledContent("Roll white D", value: rgb(shown.dWhite)).monospacedDigit()
                let flagged = a.flagged
                if a.neutral == nil || a.wide?.neutral == nil {
                    Text(a.wide == nil
                         ? "Re-analyse to base Roll colour on the roll's greys. This changes frames with automatic Roll colour points."
                         : "Too little grey in this roll: Roll colour uses the median of the frames' points.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if a.framePoints == nil {
                    Text("Re-analyse to check frames for over- and underexposure.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if flagged.isEmpty {
                    Label("No over- or underexposed frames", systemImage: "checkmark")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(flagged) { f in
                        Button {
                            if let url = model.files.first(where: { $0.lastPathComponent == f.name }) {
                                model.selection = url
                            }
                        } label: {
                            HStack {
                                ExposureBadge(exposure: f.exposure)
                                Text(f.name).lineLimit(1).truncationMode(.middle)
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .help(f.exposure.help)
                    }
                }
            }
        } header: {
            InspectorHeader("Roll")
        } footer: {
            Text("Measures every cropped frame and takes the median of their points (black: lower quartile), so a few badly exposed frames can't shift the roll. Roll colour takes its balance from the grey areas found across the frames. Frames far off the roll get a Dense / Thin flag. Uncropped frames are skipped: rebate and holder would distort it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var status: String {
        if model.isAnalysing { return "Analysing…" }
        switch model.rollAnalysisState {
        case .none: return "Not analysed"
        case .stale: return "Out of date — re-analyse"
        case .current:
            let d = model.rollAnalysis.map { $0.date.formatted(date: .omitted, time: .shortened) } ?? ""
            return "Analysed \(d)"
        }
    }

    private var icon: String {
        switch model.rollAnalysisState {
        case .none: "circle.dashed"
        case .stale: "exclamationmark.triangle"
        case .current: "checkmark.circle"
        }
    }

    private var iconColor: Color {
        switch model.rollAnalysisState {
        case .none: .secondary
        case .stale: .orange
        case .current: .green
        }
    }

    private func counts(_ c: (frames: [AppModel.AnalysisCandidate], uncropped: Int, noBase: Int)) -> String {
        var parts = ["\(c.frames.count) frame\(c.frames.count == 1 ? "" : "s") to analyse"]
        if !model.rollExcluded.isEmpty { parts.append("\(model.rollExcluded.count) excluded") }
        if c.uncropped > 0 { parts.append("\(c.uncropped) not cropped") }
        if c.noBase > 0 { parts.append("\(c.noBase) without base") }
        return parts.joined(separator: " · ")
    }

    private func rgb(_ v: SIMD3<Float>) -> String {
        String(format: "%.3f  %.3f  %.3f", Double(v.x), Double(v.y), Double(v.z))
    }
}

// MARK: - Controls

// ValueSlider lives in PrecisionSlider.swift.

/// C5: pin a finished frame and match others against it by eye (side by side / hold R) or by
/// white balance.
struct ReferenceSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        InspectorGroup {
            HStack {
                Image(systemName: model.referenceURL == nil ? "pin.slash" : "pin.fill")
                    .foregroundStyle(.secondary)
                Text(model.referenceName.map { model.isReferenceFrame ? "\($0) (this frame)" : $0 } ?? "None")
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                if model.isRenderingReference { ProgressView().controlSize(.small) }
            }
            .font(.callout)
            HStack {
                Button(model.isReferenceFrame ? "Pinned" : "Pin This Frame") { model.setReference() }
                    .disabled(model.isReferenceFrame || model.selection == nil)
                    .help("Use this frame as the reference (⇧R)")
                Spacer()
                Toggle("Side by Side", isOn: $model.referenceSideBySide)
                    .toggleStyle(.button)
                    .disabled(model.referenceURL == nil)
                    .help("Show the reference next to this frame (⌥⌘R)")
            }
            HStack {
                Button("Match WB to Reference") { model.matchWhiteBalanceToReference() }
                    .disabled(!model.canMatchReference)
                    .help("Set temperature/tint so this frame's neutral midtones match the reference (⇧⌥⌘W)")
                Spacer()
                Button("Clear") { model.clearReference() }
                    .disabled(model.referenceURL == nil)
            }
        } header: {
            Text("Reference")
        } footer: {
            Text("Hold R to flash the reference in place of this frame — best for judging casts.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}


// MARK: - Source mode (negative scan / digital positive)

struct SourceModeSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        InspectorGroup {
            HStack {
                Picker("Mode", selection: Binding(get: { model.open.source },
                                                  set: { model.setSource($0) })) {
                    ForEach(SourceKind.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(model.selection == nil)
                Menu("Roll") {
                    Button("Set Whole Roll to Negative") { model.setSourceForRoll(.negative) }
                    Button("Set Whole Roll to Positive") { model.setSourceForRoll(.positive) }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Switch every frame of this folder")
            }
            Button("Reset Frame") { model.resetFrame() }
                .disabled(model.selection == nil)
                .help("Clear every adjustment of this frame and start from scratch (⇧⌘⌫, undo with ⌘Z)")
        } footer: {
            Text(model.open.isPositive
                 ? "Digital photo: no film-base division and no inversion. White balance as shot, filmic base curve."
                 : "Camera scan of a colour negative: film-base division and density inversion.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
