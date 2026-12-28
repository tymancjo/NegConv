import SwiftUI

extension LayerMask.Kind {
    var symbol: String {
        switch self {
        case .linear: "square.tophalf.filled"
        case .radial: "circle.dashed.inset.filled"
        case .full: "square.fill"
        }
    }
}

/// Inspector controls that narrow a layer's mask by brightness and by colour.
struct MaskRangeControls: View {
    @Environment(AppModel.self) private var model
    @Binding var mask: LayerMask

    var body: some View {
        header("Brightness", isOn: $mask.brightness.enabled, pick: .brightness,
               help: "Only where the photo has this brightness") {
            if mask.brightness.enabled {
                ScrubValue(value: $mask.brightness.low, range: 0...mask.brightness.high,
                           text: String(format: "%.0f", mask.brightness.low * 100), scale: 100)
                Text("–").foregroundStyle(.secondary)
                ScrubValue(value: $mask.brightness.high, range: mask.brightness.low...1,
                           text: String(format: "%.0f", mask.brightness.high * 100), scale: 100)
            }
        }
        if mask.brightness.enabled {
            RangeTrack(low: $mask.brightness.low, high: $mask.brightness.high)
            ValueSlider(title: "Softness", value: $mask.brightness.softness, range: 0...0.5, format: "",
                        scale: 100, defaultValue: BrightnessRange().softness, scaledFormat: "%.0f")
        }

        header("Colour", isOn: $mask.colour.enabled, pick: .colour,
               help: "Only where the photo has this colour; greys are left out") {
            if mask.colour.enabled {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(oklabHue: mask.colour.hue))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.secondary.opacity(0.5), lineWidth: 0.5))
                    .frame(width: 28, height: 14)
                    .help("The colour this layer works on")
            }
        }
        if mask.colour.enabled {
            ValueSlider(title: "Hue", value: $mask.colour.hue, range: 0...360, format: "%.0f°",
                        defaultValue: ColourRange().hue)
            ValueSlider(title: "Width", value: $mask.colour.width, range: 5...300, format: "%.0f°",
                        defaultValue: ColourRange().width)
            ValueSlider(title: "Softness", value: $mask.colour.softness, range: 0...90, format: "%.0f°",
                        defaultValue: ColourRange().softness)
        }
    }

    private func header(_ title: String, isOn: Binding<Bool>, pick: MaskPick, help: String,
                        @ViewBuilder value: () -> some View) -> some View {
        HStack {
            Toggle(title, isOn: isOn)
                .toggleStyle(.checkbox)
                .labeledContentStyle(.automatic)      // box in front of its title
                .help(help)
            Spacer()
            value()
            Toggle(isOn: Binding(get: { model.maskPick == pick },
                                 set: { on in
                                     if on { model.tool = .mask }
                                     model.maskPick = on ? pick : nil
                                 })) {
                Label("Pick", systemImage: "eyedropper")
                    .labelStyle(.iconOnly)
            }
            .toggleStyle(.button)
            .help("Click the photo to set the range")
        }
    }
}

private extension Color {
    /// A medium-bright, moderately saturated colour of this OkLab hue (degrees), for swatches.
    init(oklabHue h: Float) {
        let a = 0.13 * cosf(h * .pi / 180), b = 0.13 * sinf(h * .pi / 180), L: Float = 0.7
        func cube(_ v: Float) -> Float { v * v * v }
        let l = cube(L + 0.3963377774 * a + 0.2158037573 * b)
        let m = cube(L - 0.1055613458 * a - 0.0638541728 * b)
        let s = cube(L - 0.0894841775 * a - 1.2914855480 * b)
        func unit(_ v: Float) -> Double { Double(min(max(v, 0), 1)) }
        self.init(.sRGBLinear,
                  red: unit(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
                  green: unit(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
                  blue: unit(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s))
    }
}

/// Slider with two handles on a black-to-white track, 0…1. Works like `PrecisionTrack`: relative
/// drag, ⇧ for fine, a click on the track brings the nearer handle there, double-click opens the
/// nearer end completely.
struct RangeTrack: View {
    @Binding var low: Float
    @Binding var high: Float

    @Environment(\.isEnabled) private var isEnabled
    @State private var drag: DragState?
    @State private var lastTap: (time: TimeInterval, x: CGFloat)?

    private struct DragState {
        var isLow: Bool
        var lastX: CGFloat
        var raw: Float
        var consumed = false
    }

    private let thumb: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width - thumb, 1)
            let x0 = CGFloat(low) * w + thumb / 2, x1 = CGFloat(high) * w + thumb / 2
            ZStack(alignment: .leading) {
                LinearGradient(colors: [.black, .white], startPoint: .leading, endPoint: .trailing)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.secondary.opacity(0.5), lineWidth: 0.5))
                    .frame(height: 6)
                    .padding(.horizontal, thumb / 2)
                Rectangle()
                    .fill(.tint)
                    .frame(width: max(x1 - x0, 0), height: 2)
                    .offset(x: x0, y: 6)
                handle.offset(x: x0 - thumb / 2)
                handle.offset(x: x1 - thumb / 2)
            }
            .opacity(isEnabled ? 1 : 0.5)
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { g in changed(g, width: w, x0: x0, x1: x1) }
                    .onEnded { g in
                        let click = abs(g.translation.width) < 3 && !(drag?.consumed ?? false)
                        lastTap = click ? (ProcessInfo.processInfo.systemUptime, g.startLocation.x) : nil
                        drag = nil
                    }
            )
        }
        .frame(height: 20)
        .help("Drag the two ends (hold ⇧ for fine) · double-click an end to open it completely")
        .accessibilityElement()
        .accessibilityLabel("Brightness range")
        .accessibilityValue(Text(String(format: "%.0f to %.0f", low * 100, high * 100)))
    }

    private var handle: some View {
        Circle()
            .fill(Color.white)
            .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.3), radius: 1, y: 0.5)
            .frame(width: thumb, height: thumb)
    }

    private func changed(_ g: DragGesture.Value, width w: CGFloat, x0: CGFloat, x1: CGFloat) {
        guard isEnabled else { return }
        let x = g.startLocation.x
        guard var d = drag else {
            // Nearest handle; with both on one spot, the one that can move to that side.
            let isLow = abs(x - x0) == abs(x - x1) ? x < x0 || low >= 1 : abs(x - x0) < abs(x - x1)
            if let t = lastTap, ProcessInfo.processInfo.systemUptime - t.time < NSEvent.doubleClickInterval,
               abs(x - t.x) < 5 {
                if isLow { low = 0 } else { high = 1 }
                lastTap = nil
                drag = DragState(isLow: isLow, lastX: x, raw: 0, consumed: true)
                return
            }
            var raw = isLow ? low : high
            if abs(x - (isLow ? x0 : x1)) > thumb * 0.75 {
                raw = Float(min(max((x - thumb / 2) / w, 0), 1))
                set(isLow, raw)
            }
            drag = DragState(isLow: isLow, lastX: g.location.x, raw: raw)
            return
        }
        guard !d.consumed else { return }
        let dx = g.location.x - d.lastX
        d.lastX = g.location.x
        d.raw = min(max(d.raw + Float(dx / w) * (Precision.isFine ? Precision.fineFactor : 1), 0), 1)
        drag = d
        set(d.isLow, d.raw)
    }

    private func set(_ isLow: Bool, _ v: Float) {
        if isLow { low = min(v, high) } else { high = max(v, low) }
    }
}
