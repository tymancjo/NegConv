import SwiftUI

/// On-image handles for local adjustment layers (layer tool).
///
/// Linear (graduated filter): ● full-effect line, ○ zero-effect line, dashed midline;
/// drag ● or ○ to set position, angle and fade length, drag ◆ (or the midline) to move both.
/// Radial: ◆ centre moves it, ● resizes/rotates the first axis, ○ sets the second axis;
/// the dashed inner ellipse shows where the soft edge starts.
/// Other layers are drawn faintly; select them in the Inspector.
struct LayerOverlay: View {
    @Environment(AppModel.self) private var model
    let viewSize: CGSize

    private enum Part { case a, b, axis2, move }

    private struct DragState {
        let part: Part
        let startView: CGPoint
        let mask: LayerMask
    }

    @State private var drag: DragState?
    /// The crosshair cursor of the range picker is on.
    @State private var picking = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let img = imageRect {
                ForEach(model.recipe.layers) { layer in
                    if layer.id != model.selectedLayerID, layer.enabled {
                        shape(layer.mask, selected: false)
                            .clipShape(RectShape(rect: img))
                            .allowsHitTesting(false)
                    }
                }
                if let layer = model.selectedLayer, model.maskPick == nil {
                    shape(layer.mask, selected: true)
                        .clipShape(RectShape(rect: img))
                    handles(layer.mask)
                }
            }

            if let pick = model.maskPick {
                Color.white.opacity(0.001)
                    .onTapGesture(coordinateSpace: .local) { p in
                        guard let n = model.framedNormalized(fromView: p, viewSize: viewSize),
                              CGRect(x: 0, y: 0, width: 1, height: 1).contains(n) else { return }
                        model.pickMaskRange(pick, at: n)
                    }
                    .onHover { inside in
                        guard inside != picking else { return }
                        picking = inside
                        if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
                    }
                    .onDisappear { if picking { NSCursor.pop(); picking = false } }
            }

            Text(hint)
                .font(.callout)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
                .position(x: viewSize.width / 2, y: 22)
                .allowsHitTesting(false)
        }
        .frame(width: viewSize.width, height: viewSize.height)
    }

    private var hint: String {
        guard let l = model.selectedLayer else { return "Add a Gradient, Radial or Full layer in the Inspector  ·  Return done" }
        switch model.maskPick {
        case .brightness: return "Click the brightness this layer should work on  ·  Esc cancel"
        case .colour: return "Click the colour this layer should work on  ·  Esc cancel"
        case nil: break
        }
        switch l.mask.kind {
        case .linear: return "Drag ● full effect  ·  ○ fade end  ·  ◆ move  ·  M show mask  ·  ⌫ delete  ·  Return done"
        case .radial: return "Drag ◆ move  ·  ● size & angle  ·  ○ width  ·  M show mask  ·  ⌫ delete  ·  Return done"
        case .full: return "Whole picture: narrow it by Brightness or Colour  ·  M show mask  ·  ⌫ delete  ·  Return done"
        }
    }

    // MARK: Geometry in view space

    private var imageRect: CGRect? {
        guard let p0 = model.viewPoint(fromFramed: CGPoint(x: 0, y: 1), viewSize: viewSize),
              let p1 = model.viewPoint(fromFramed: CGPoint(x: 1, y: 0), viewSize: viewSize) else { return nil }
        return CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y), width: abs(p1.x - p0.x), height: abs(p1.y - p0.y))
    }

    private func v(_ s: CGPoint) -> CGPoint { model.layerViewPoint(fromSource: s, viewSize: viewSize) ?? .zero }

    /// View-space description of a mask: points a, b, second-axis end, midpoint, unit normal.
    private struct ViewShape {
        var a, b, axis2, mid: CGPoint
        var dir: CGVector          // b − a
        var length: CGFloat
        var normal: CGVector       // unit, perpendicular to dir
    }

    private func viewShape(_ m: LayerMask) -> ViewShape {
        let a = v(m.a), b = v(m.b)
        let d = CGVector(dx: b.x - a.x, dy: b.y - a.y)
        let len = max(hypot(d.dx, d.dy), 0.001)
        let n = CGVector(dx: -d.dy / len, dy: d.dx / len)
        let axis2 = CGPoint(x: a.x + n.dx * len * m.ratio, y: a.y + n.dy * len * m.ratio)
        return ViewShape(a: a, b: b, axis2: axis2, mid: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2),
                         dir: d, length: len, normal: n)
    }

    // MARK: Drawing

    private func linePath(through p: CGPoint, _ s: ViewShape) -> Path {
        let far = max(viewSize.width, viewSize.height) * 2
        return Path { path in
            path.move(to: CGPoint(x: p.x - s.normal.dx * far, y: p.y - s.normal.dy * far))
            path.addLine(to: CGPoint(x: p.x + s.normal.dx * far, y: p.y + s.normal.dy * far))
        }
    }

    private func ellipsePath(_ s: ViewShape, ratio: CGFloat, scale k: CGFloat) -> Path {
        let r1 = s.length * k, r2 = s.length * ratio * k
        return Path(ellipseIn: CGRect(x: -r1, y: -r2, width: 2 * r1, height: 2 * r2))
            .applying(CGAffineTransform(rotationAngle: atan2(s.dir.dy, s.dir.dx))
                .concatenating(CGAffineTransform(translationX: s.a.x, y: s.a.y)))
    }

    @ViewBuilder
    private func shape(_ m: LayerMask, selected: Bool) -> some View {
        let s = viewShape(m)
        let colour = selected ? Color.white : Color.white.opacity(0.35)
        switch m.kind {
        case .linear:
            ZStack {
                outlined(linePath(through: s.a, s), colour: colour, width: selected ? 1.5 : 1)
                outlined(linePath(through: s.b, s), colour: colour, width: selected ? 1.5 : 1)
                outlined(linePath(through: s.mid, s), colour: colour, width: 1, dash: [6, 4])
                    .contentShape(linePath(through: s.mid, s).strokedPath(StrokeStyle(lineWidth: 14)))
                    .gesture(dragGesture(.move, startView: s.mid, mask: m))
            }
        case .radial:
            ZStack {
                outlined(ellipsePath(s, ratio: m.ratio, scale: 1), colour: colour, width: selected ? 1.5 : 1)
                if m.feather < 0.99 {
                    outlined(ellipsePath(s, ratio: m.ratio, scale: CGFloat(1 - m.feather)),
                             colour: colour.opacity(0.8), width: 1, dash: [5, 4])
                }
            }
            .allowsHitTesting(false)
        case .full:
            EmptyView()
        }
    }

    private func outlined(_ p: Path, colour: Color, width: CGFloat, dash: [CGFloat] = []) -> some View {
        ZStack {
            p.stroke(Color.black.opacity(0.45), style: StrokeStyle(lineWidth: width + 2, dash: dash))
            p.stroke(colour, style: StrokeStyle(lineWidth: width, dash: dash))
        }
    }

    @ViewBuilder
    private func handles(_ m: LayerMask) -> some View {
        let s = viewShape(m)
        switch m.kind {
        case .linear:
            knob(filled: true).position(s.a).gesture(dragGesture(.a, startView: s.a, mask: m))
            knob(filled: false).position(s.b).gesture(dragGesture(.b, startView: s.b, mask: m))
            diamond.position(s.mid).gesture(dragGesture(.move, startView: s.mid, mask: m))
        case .radial:
            diamond.position(s.a).gesture(dragGesture(.move, startView: s.a, mask: m))
            knob(filled: true).position(s.b).gesture(dragGesture(.b, startView: s.b, mask: m))
            knob(filled: false).position(s.axis2).gesture(dragGesture(.axis2, startView: s.axis2, mask: m))
        case .full:
            EmptyView()
        }
    }

    private func knob(filled: Bool) -> some View {
        Circle()
            .fill(filled ? Color.yellow : Color.black.opacity(0.25))
            .overlay(Circle().stroke(Color.yellow, lineWidth: 2))
            .background(Circle().stroke(Color.black.opacity(0.5), lineWidth: 4))
            .frame(width: 12, height: 12)
            .padding(6)                      // larger hit area
            .contentShape(Circle())
    }

    private var diamond: some View {
        Rectangle()
            .fill(Color.white)
            .overlay(Rectangle().stroke(Color.black.opacity(0.6), lineWidth: 1))
            .frame(width: 10, height: 10)
            .rotationEffect(.degrees(45))
            .padding(6)
            .contentShape(Rectangle())
    }

    // MARK: Dragging

    private func dragGesture(_ part: Part, startView: CGPoint, mask: LayerMask) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { g in
                if drag == nil { drag = DragState(part: part, startView: startView, mask: mask) }
                guard let d = drag, g.translation != .zero else { return }
                let p = CGPoint(x: d.startView.x + g.translation.width, y: d.startView.y + g.translation.height)
                apply(d, toView: p)
            }
            .onEnded { _ in drag = nil }
    }

    private func apply(_ d: DragState, toView p: CGPoint) {
        guard let src = model.layerSourcePoint(fromView: p, viewSize: viewSize) else { return }
        var m = d.mask
        switch d.part {
        case .a:
            m.a = src
        case .b:
            m.b = src
        case .move:
            guard let s0 = model.layerSourcePoint(fromView: d.startView, viewSize: viewSize) else { return }
            let dx = src.x - s0.x, dy = src.y - s0.y
            m.a = CGPoint(x: d.mask.a.x + dx, y: d.mask.a.y + dy)
            m.b = CGPoint(x: d.mask.b.x + dx, y: d.mask.b.y + dy)
        case .axis2:
            // Ratio = distance from the centre along the normal / first semi-axis (view space is
            // a uniform scale of pixel space, so the ratio carries over).
            let s = viewShape(d.mask)
            let along = abs((p.x - s.a.x) * s.normal.dx + (p.y - s.a.y) * s.normal.dy)
            m.ratio = min(max(along / s.length, 0.05), 20)
        }
        model.updateSelectedLayer { $0.mask = m }
    }
}

/// Clip shape for a fixed rectangle in the overlay's coordinate space.
private struct RectShape: Shape {
    let rect: CGRect
    func path(in _: CGRect) -> Path { Path(rect) }
}
