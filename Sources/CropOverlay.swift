import SwiftUI

/// Crop aspect-ratio lock. Ratio is long edge : short edge, in output pixels; the orientation
/// (landscape / portrait) follows the crop itself and can be swapped.
enum CropAspect: String, CaseIterable, Identifiable {
    case free, r3x2, r4x3, r645, r5x4, r7x5, r1x1, r16x9
    var id: String { rawValue }
    var label: String {
        switch self {
        case .free: return "Free"
        case .r3x2: return "3:2"
        case .r4x3: return "4:3"
        case .r645: return "6×4.5"
        case .r5x4: return "5:4 (8×10)"
        case .r7x5: return "7:5 (5×7)"
        case .r1x1: return "1:1"
        case .r16x9: return "16:9"
        }
    }
    /// Long / short, nil for free.
    var ratio: CGFloat? {
        switch self {
        case .free: return nil
        case .r3x2: return 3.0 / 2
        case .r4x3: return 4.0 / 3
        case .r645: return 56.0 / 41.5        // 645 gate ≈ 56 × 41.5 mm (1.349)
        case .r5x4: return 5.0 / 4
        case .r7x5: return 7.0 / 5
        case .r1x1: return 1
        case .r16x9: return 16.0 / 9
        }
    }
}

/// Interactive crop rectangle drawn over the (uncropped, oriented) preview.
/// Works in normalised y-up coordinates so it shares the recipe's representation directly.
struct CropOverlay: View {
    /// Size of the oriented image being displayed (any resolution; only the aspect matters).
    let imageSize: CGSize
    /// Size of the shown picture relative to fit (`AppModel.fitZoom`).
    var zoom: CGFloat = 1
    @Binding var crop: CGRect

    @State private var dragStart: CGRect?
    /// Remembered across frames and launches, so a whole roll can be cropped to one print ratio.
    @AppStorage("cropAspect") private var aspectRaw = CropAspect.free.rawValue
    @State private var portrait = false

    private var aspect: CropAspect { CropAspect(rawValue: aspectRaw) ?? .free }
    /// Normalised-coordinate scale: image width / height.
    private var k: CGFloat { imageSize.height > 0 ? imageSize.width / imageSize.height : 1 }
    /// Normalised height per normalised width for the locked ratio, nil when free.
    private var hPerW: CGFloat? {
        guard let a = aspect.ratio else { return nil }
        return k / (portrait ? 1 / a : a)
    }

    enum Handle: CaseIterable, Hashable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

        var movesLeft: Bool { self == .topLeft || self == .left || self == .bottomLeft }
        var movesRight: Bool { self == .topRight || self == .right || self == .bottomRight }
        var movesTop: Bool { self == .topLeft || self == .top || self == .topRight }
        var movesBottom: Bool { self == .bottomLeft || self == .bottom || self == .bottomRight }
        var isCorner: Bool { (movesLeft || movesRight) && (movesTop || movesBottom) }
    }

    var body: some View {
        GeometryReader { geo in
            let fit = FitLayout.fitRect(content: imageSize, in: geo.size, zoom: zoom)
            let r = viewRect(fit)

            ZStack(alignment: .topLeading) {
                // Dim everything outside the crop.
                Path { p in
                    p.addRect(CGRect(origin: .zero, size: geo.size))
                    p.addRect(r)
                }
                .fill(Color.black.opacity(0.6), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)

                // Rule of thirds.
                Path { p in
                    for i in 1...2 {
                        let x = r.minX + r.width * CGFloat(i) / 3
                        let y = r.minY + r.height * CGFloat(i) / 3
                        p.move(to: CGPoint(x: x, y: r.minY)); p.addLine(to: CGPoint(x: x, y: r.maxY))
                        p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: r.maxX, y: y))
                    }
                }
                .stroke(Color.white.opacity(0.35), lineWidth: 0.5)
                .allowsHitTesting(false)

                // Drag inside to move.
                Rectangle()
                    .fill(Color.white.opacity(0.001))
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                    .gesture(moveGesture(fit))

                Rectangle()
                    .stroke(Color.white, lineWidth: 1)
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                    .allowsHitTesting(false)

                ForEach(Handle.allCases, id: \.self) { h in
                    handleView(h)
                        .position(point(h, r))
                        .gesture(resizeGesture(h, fit))
                }

                controls
                    .position(x: geo.size.width / 2, y: 24)
            }
        }
        .onAppear { portrait = isPortrait(crop); conformToAspect() }
        .onChange(of: aspectRaw) { portrait = isPortrait(crop); conformToAspect() }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Picker("Ratio", selection: $aspectRaw) {
                ForEach(CropAspect.allCases) { Text($0.label).tag($0.rawValue) }
            }
            .labelsHidden()
            .fixedSize()
            .help("Lock the crop to a print ratio")
            if aspect.ratio != nil, aspect != .r1x1 {
                Button { swapOrientation() } label: {
                    Image(systemName: portrait ? "rectangle.portrait" : "rectangle")
                }
                .buttonStyle(.borderless)
                .help("Swap landscape / portrait")
            }
            Text(ratioReadout).monospacedDigit().foregroundStyle(.secondary)
            Text("Drag edges or corners  ·  Return to apply")
        }
        .font(.callout)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
    }

    /// Current crop's long:short ratio in pixels, e.g. "1.500".
    private var ratioReadout: String {
        let w = crop.width * k, h = crop.height
        guard w > 0, h > 0 else { return "" }
        return String(format: "%.3f", max(w, h) / min(w, h))
    }

    private func isPortrait(_ r: CGRect) -> Bool { r.height > r.width * k }

    /// Snap the crop to the locked ratio: largest such rect, same centre, inside the current crop.
    private func conformToAspect() {
        guard let q = hPerW else { return }
        let w = crop.width * k, h = crop.height
        if let a = aspect.ratio, w > 0, h > 0, abs(max(w, h) / min(w, h) - a) < 0.002,
           isPortrait(crop) == portrait { return }
        crop = Self.conform(crop, hPerW: q)
    }

    /// Swap orientation around the same centre, as large as the old long edge allows.
    private func swapOrientation() {
        portrait.toggle()
        guard let q = hPerW else { return }
        let side = max(crop.width * k, crop.height)         // in height units
        let sq = CGRect(x: crop.midX - side / k / 2, y: crop.midY - side / 2,
                        width: side / k, height: side)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        crop = Self.conform(sq, hPerW: q)
    }

    static func conform(_ r: CGRect, hPerW q: CGFloat) -> CGRect {
        var w = r.width, h = w * q
        if h > r.height { h = r.height; w = h / q }
        return CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
    }

    // MARK: - Geometry

    /// Normalised y-up crop → SwiftUI (y-down) rect in points.
    private func viewRect(_ fit: CGRect) -> CGRect {
        CGRect(x: fit.minX + crop.minX * fit.width,
               y: fit.minY + (1 - crop.maxY) * fit.height,
               width: crop.width * fit.width,
               height: crop.height * fit.height)
    }

    private func point(_ h: Handle, _ r: CGRect) -> CGPoint {
        let x = h.movesLeft ? r.minX : (h.movesRight ? r.maxX : r.midX)
        let y = h.movesTop ? r.minY : (h.movesBottom ? r.maxY : r.midY)
        return CGPoint(x: x, y: y)
    }

    @ViewBuilder
    private func handleView(_ h: Handle) -> some View {
        let size: CGSize = h.isCorner ? CGSize(width: 12, height: 12)
            : (h.movesTop || h.movesBottom ? CGSize(width: 22, height: 6) : CGSize(width: 6, height: 22))
        Rectangle()
            .fill(Color.white)
            .overlay(Rectangle().stroke(Color.black.opacity(0.5), lineWidth: 0.5))
            .frame(width: size.width, height: size.height)
            .frame(width: 28, height: 28)          // larger hit area
            .contentShape(Rectangle())
    }

    // MARK: - Gestures

    private func moveGesture(_ fit: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { v in
                let start = dragStart ?? crop
                if dragStart == nil { dragStart = crop }
                let du = v.translation.width / fit.width
                let dv = -v.translation.height / fit.height      // view y-down → y-up
                let dx = min(max(du, -start.minX), 1 - start.maxX)
                let dy = min(max(dv, -start.minY), 1 - start.maxY)
                crop = start.offsetBy(dx: dx, dy: dy)
            }
            .onEnded { _ in dragStart = nil }
    }

    private func resizeGesture(_ h: Handle, _ fit: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                let start = dragStart ?? crop
                if dragStart == nil { dragStart = crop }
                crop = Self.resize(start, h,
                                   du: v.translation.width / fit.width,
                                   dv: -v.translation.height / fit.height,
                                   hPerW: hPerW)
            }
            .onEnded { _ in dragStart = nil }
    }

    /// Resize keeping a locked ratio (`hPerW` = normalised height per normalised width).
    /// Corners: the opposite corner stays put, size follows whichever axis the drag pushes
    /// further. Edges: that edge moves, the crop grows/shrinks symmetrically across the other
    /// axis. Always clamped inside the image.
    static func resize(_ r: CGRect, _ h: Handle, du: CGFloat, dv: CGFloat, hPerW q: CGFloat?) -> CGRect {
        let free = resize(r, h, du: du, dv: dv)
        guard let q else { return free }
        if h.isCorner {
            let ax = h.movesLeft ? r.maxX : r.minX
            let ay = h.movesTop ? r.minY : r.maxY            // y-up: top handle moves maxY
            var w = free.width
            if free.height > w * q { w = free.height / q }
            let maxW = h.movesLeft ? ax : 1 - ax
            let maxH = h.movesTop ? 1 - ay : ay
            w = max(0.01, min(w, maxW, maxH / q))
            let hh = w * q
            return CGRect(x: h.movesLeft ? ax - w : ax, y: h.movesTop ? ay : ay - hh,
                          width: w, height: hh)
        } else if h.movesLeft || h.movesRight {
            let cy = r.midY
            let w = max(0.01, min(free.width, 2 * min(cy, 1 - cy) / q))
            let hh = w * q
            return CGRect(x: h.movesLeft ? r.maxX - w : r.minX, y: cy - hh / 2, width: w, height: hh)
        } else {
            let cx = r.midX
            let hh = max(0.01, min(free.height, 2 * min(cx, 1 - cx) * q))
            let w = hh / q
            return CGRect(x: cx - w / 2, y: h.movesTop ? r.minY : r.maxY - hh, width: w, height: hh)
        }
    }

    static func resize(_ r: CGRect, _ h: Handle, du: CGFloat, dv: CGFloat) -> CGRect {
        let m = Geometry.minCropSize
        var minX = r.minX, maxX = r.maxX, minY = r.minY, maxY = r.maxY
        if h.movesLeft { minX = min(max(0, r.minX + du), maxX - m) }
        if h.movesRight { maxX = max(min(1, r.maxX + du), minX + m) }
        if h.movesTop { maxY = max(min(1, r.maxY + dv), minY + m) }      // top = maxY in y-up
        if h.movesBottom { minY = min(max(0, r.minY + dv), maxY - m) }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
