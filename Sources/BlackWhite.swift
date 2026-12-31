import CoreImage
import Foundation
import simd
import SwiftUI

/// Black & white conversion of a digital photo, modelled on a glass filter in front of black & white
/// film. Stored in recipes; negatives never use it.
///
/// The scene's linear Rec. 2020 channels are mixed to one BEFORE the tone stage, so exposure,
/// Highlights, Shadows, Clarity and the base curve then work on the black & white picture, as film
/// would have recorded it. Mixing channels keeps skies smooth, where darkening a hue afterwards
/// gets blotchy.
struct BlackWhite: Codable, Equatable {
    enum Filter: String, Codable, CaseIterable, Identifiable {
        case none, yellow, orange, red, green
        var id: String { rawValue }
        var title: String { rawValue.capitalized }

        /// Weights of linear Rec. 2020 red, green, blue. Each row sums to 1, so greys, snow and
        /// concrete keep their brightness. `none` is plain luminance; the others subtract a little of
        /// the opposite colours to come near real filter strengths.
        var weights: SIMD3<Float> {
            switch self {
            case .none: SIMD3(0.2627, 0.6780, 0.0593)
            case .yellow: SIMD3(0.62, 0.48, -0.10)
            case .orange: SIMD3(1.00, 0.12, -0.12)
            case .red: SIMD3(1.50, -0.34, -0.16)
            case .green: SIMD3(-0.25, 1.33, -0.08)
            }
        }
    }

    var enabled = false
    var filter: Filter = .orange
    /// 0…1: from plain luminance to the full filter.
    var strength: Float = 1
    /// Brightness of each colour, −1…1 (±1.5 EV for a clear colour, fading out towards grey).
    /// Indexed by `ColorMix.Band`.
    var brightness = [Float](repeating: 0, count: 8)

    /// OkLab hues (degrees) of the bands of the colour mixer, for medium saturation.
    static let hues: [Float] = [23, 65, 109, 143, 195, 267, 305, 338]
    /// Relative saturation (`MaskSample.saturation`) over which the colour sliders fade in.
    static let neutral: ClosedRange<Float> = 0.015...0.10

    var weights: SIMD3<Float> {
        let n = Filter.none.weights
        return n + (filter.weights - n) * min(max(strength, 0), 1)
    }

    /// Variance of filtered / plain brightness that counts as noise, times the brightness: 9 × (3 σ)
    /// a D810's shot noise at base ISO, for how far the weights are from plain luminance.
    var noise: Float {
        let d = weights - Filter.none.weights
        return 9 * 4e-5 * simd_length_squared(d)
    }

    /// Needs the smooth colours of `Pipeline.blackWhiteColours`.
    var usesColours: Bool { hasBrightness || noise > 0 }

    var hasBrightness: Bool { brightness.contains { $0 != 0 } }

    /// The two bands a hue lies between, with their shares. Same rule as `negBlackWhite`.
    static func bands(at hue: Float) -> [(band: Int, share: Float)] {
        let h = hue < hues[0] ? hue + 360 : hue
        let i = hues.lastIndex { h >= $0 } ?? 7
        let next = i == 7 ? hues[0] + 360 : hues[i + 1]
        let t = (h - hues[i]) / (next - hues[i])
        return [(i, 1 - t), ((i + 1) % 8, t)]
    }
}

extension BlackWhite {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = BlackWhite()
        let s = (try? c.decodeIfPresent(Float.self, forKey: .strength)) ?? d.strength
        let b = (try? c.decodeIfPresent([Float].self, forKey: .brightness)) ?? d.brightness
        self.init(enabled: (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled,
                  filter: (try? c.decodeIfPresent(Filter.self, forKey: .filter)) ?? d.filter,
                  strength: min(max(s, 0), 1),
                  brightness: b.count == 8 ? b.map { min(max($0, -1), 1) } : d.brightness)
    }
}

extension EditRecipe {
    var isBlackWhite: Bool { isPositive && blackWhite.enabled }

    /// What the stages after the black & white mix see: the white balance has been used up by the mix,
    /// and nothing that works on single colours or channels may tint the grey picture.
    var afterBlackWhite: EditRecipe {
        guard isBlackWhite else { return self }
        var r = self
        r.tone.temperature = 0
        r.tone.tint = 0
        r.tone.levels = Levels(master: tone.levels.master)
        r.curves = Curves(master: curves.master)
        r.color = ColorMix()
        r.presence = Presence()
        return r
    }
}

// MARK: - Rendering

extension Pipeline {
    /// Grey picture in linear light, white balance included, exposure not. Returns the image itself
    /// when black & white is off. `colours`: the `maskSource` picture, for the colour sliders and against
    /// noise in the filters; it is smoothed along edges, so noise doesn't turn into blotches.
    static func blackWhite(_ image: CIImage, _ r: EditRecipe, colours: CIImage? = nil) -> CIImage {
        guard r.isBlackWhite else { return image }
        let b = r.blackWhite, w = b.weights
        let g = Tone(temperature: r.tone.temperature, tint: r.tone.tint).gain
        func v3(_ v: SIMD3<Float>) -> CIVector { CIVector(x: CGFloat(v.x), y: CGFloat(v.y), z: CGFloat(v.z)) }
        func v4(_ a: [Float], _ o: Int) -> CIVector {
            CIVector(x: CGFloat(a[o]), y: CGFloat(a[o + 1]), z: CGFloat(a[o + 2]), w: CGFloat(a[o + 3]))
        }
        let on = b.usesColours && colours != nil
        return Kernels.blackWhite.apply(extent: image.extent, arguments: [
            image, (on ? colours : nil) ?? image, v3(g), v3(w),
            v4(b.brightness, 0), v4(b.brightness, 4), v4(BlackWhite.hues, 0), v4(BlackWhite.hues, 4),
            CIVector(x: CGFloat(BlackWhite.neutral.lowerBound), y: CGFloat(BlackWhite.neutral.upperBound), z: on ? 1 : 0),
            NSNumber(value: powf(2, r.tone.exposureEV)), NSNumber(value: b.noise)
        ]) ?? image
    }

    /// Smooth colours of the picture the mix starts from (after the layers' exposure and white
    /// balance), or nil when they aren't needed.
    static func blackWhiteColours(_ framed: CIImage, _ r: EditRecipe, sourceSize: CGSize?) -> CIImage? {
        guard r.isBlackWhite, r.blackWhite.usesColours else { return nil }
        return maskSource(framed, r, LayerSpace(geometry: r.geometry, sourceSize: sourceSize ?? framed.extent.size))
    }
}

// MARK: - Drag on the photo

/// Press on a colour and drag up or down to make it lighter or darker.
struct BlackWhiteDragOverlay: View {
    @Environment(AppModel.self) private var model
    let imageSize: CGSize
    var zoom: CGFloat = 1

    @State private var bands: [(band: Int, share: Float)]?
    @State private var start: [Float] = []
    @State private var isDragging = false

    private var message: String {
        guard let bands, isDragging else { return "Drag up on a colour to lighten it, down to darken it (Esc: done)" }
        let now = model.open.blackWhite.brightness
        return bands.map { "\(ColorMix.Band(rawValue: $0.band)!.name) \(String(format: "%+.0f", now[$0.band] * 100))" }
            .joined(separator: "   ")
    }

    var body: some View {
        GeometryReader { geo in
            let fit = FitLayout.fitRect(content: imageSize, in: geo.size, zoom: zoom)
            ZStack {
                Color.white.opacity(0.001)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { g in
                            if !isDragging {
                                isDragging = true
                                start = model.recipe.blackWhite.brightness
                                let p = g.startLocation
                                bands = fit.contains(p)
                                    ? model.blackWhiteBands(at: CGPoint(x: (p.x - fit.minX) / fit.width,
                                                                        y: 1 - (p.y - fit.minY) / fit.height))
                                    : nil
                            }
                            guard let bands, start.count == 8 else { return }
                            let d = Float(-g.translation.height) / 200      // 200 pt = the whole slider half
                            var b = start
                            for (i, share) in bands { b[i] = (min(max(b[i] + d * share, -1), 1) * 100).rounded() / 100 }
                            if b != model.recipe.blackWhite.brightness { model.recipe.blackWhite.brightness = b }
                        }
                        .onEnded { _ in isDragging = false })
                    .onHover { inside in
                        if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                    }
                Text(message)
                    .font(.callout)
                    .monospacedDigit()
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .position(x: geo.size.width / 2, y: 22)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Inspector

struct BlackWhiteSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var open = model.open

        InspectorGroup {
            Toggle("Black & white", isOn: $open.blackWhite.enabled)
                .toggleStyle(InspectorSwitchStyle())
            if model.open.blackWhite.enabled {
                Picker("Filter", selection: $open.blackWhite.filter) {
                    ForEach(BlackWhite.Filter.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                ValueSlider(title: "Strength", value: $open.blackWhite.strength,
                            range: 0...1, format: "", scale: 100, defaultValue: 1, scaledFormat: "%.0f %%")
                    .disabled(model.open.blackWhite.filter == .none)
                // The Lens switch again, always in this place: here is where fringes get in the way.
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Remove colour fringes", isOn: $open.removeFringes)
                        .toggleStyle(InspectorSwitchStyle())
                    Text(model.open.removeFringes && model.preview?.fringesFound == false
                         ? "No fringes to correct in this photo."
                         : "Fringes show as thin dark edges, mostly with Orange and Red. Same switch as in Lens.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Text("Brightness of colours").fontWeight(.medium)
                    Spacer()
                    Toggle(isOn: Binding(get: { model.tool == .colorPick },
                                         set: { model.tool = $0 ? .colorPick : .none })) {
                        Image(systemName: "hand.draw")
                    }
                    .toggleStyle(.button)
                    .help("Drag up or down on a colour in the photo (⌥⌘M)")
                }
                .padding(.top, 4)
                ForEach(ColorMix.Band.allCases) { b in
                    HStack(alignment: .top, spacing: 8) {
                        Circle()
                            .fill(Color(hue: b.centre / 360, saturation: 0.85, brightness: 0.9))
                            .frame(width: 10, height: 10)
                            .padding(.top, 3)
                        ValueSlider(title: b.name, value: $open.blackWhite.brightness[b.rawValue],
                                    range: -1...1, format: "", scale: 100)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Reset") {
                    model.open.blackWhite = BlackWhite(enabled: model.open.blackWhite.enabled)
                }
                .disabled(model.open.blackWhite == BlackWhite(enabled: model.open.blackWhite.enabled))
            }
        } header: {
            InspectorHeader("Black & White")
        } footer: {
            Text(model.open.blackWhite.enabled
                 ? "Works like a glass filter in front of black & white film: orange and red darken a blue sky, green lightens leaves. White balance still counts. The colour mixer and Presence come back when this is off."
                 : "Black & white with colour filters and a brightness slider for each colour. Digital photos only.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
