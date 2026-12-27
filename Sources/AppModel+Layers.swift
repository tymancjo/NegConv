import AppKit
import CoreGraphics

/// Local adjustment layers: creation, selection, editing and keys.
extension AppModel {

    var selectedLayerIndex: Int? { recipe.layers.firstIndex { $0.id == selectedLayerID } }
    var selectedLayer: AdjustLayer? { selectedLayerIndex.map { recipe.layers[$0] } }

    /// Width / height of the framed (cropped) image in pixels, for sensible default shapes.
    private var framedAspect: CGFloat {
        let c = recipe.geometry.crop
        return (orientedAspect ?? 1.5) * c.width / max(c.height, 0.01)
    }

    /// New layer with a default shape in the visible frame. Linear: a graduated filter, full
    /// effect at the top edge fading out by the middle (the classic sky ND). Radial: a centred
    /// ellipse over ~60 % of the frame. Full: the whole picture, to be narrowed by brightness or colour.
    func addLayer(_ kind: LayerMask.Kind) {
        guard let aspect = orientedAspect else { return }
        let g = recipe.geometry
        func src(_ x: CGFloat, _ y: CGFloat) -> CGPoint { g.sourcePoint(fromFramed: CGPoint(x: x, y: y), aspect: aspect) }
        var l = AdjustLayer()
        l.mask.kind = kind
        let n = recipe.layers.filter { $0.mask.kind == kind }.count + 1
        switch kind {
        case .linear:
            l.name = "Gradient \(n)"
            l.mask.a = src(0.5, 0.95)
            l.mask.b = src(0.5, 0.5)
        case .radial:
            l.name = "Radial \(n)"
            l.mask.a = src(0.5, 0.5)
            l.mask.b = src(0.8, 0.5)               // semi-axis = 30 % of the frame width
            l.mask.ratio = 1 / framedAspect        // … and 30 % of its height
        case .full:
            l.name = "Full \(n)"
        }
        recipe.layers.append(l)
        selectedLayerID = l.id
        tool = .mask
    }

    func selectLayer(_ id: UUID) {
        selectedLayerID = id
        tool = .mask
    }

    func deleteSelectedLayer() {
        guard let i = selectedLayerIndex else { return }
        recipe.layers.remove(at: i)
        selectedLayerID = recipe.layers.isEmpty ? nil : recipe.layers[min(i, recipe.layers.count - 1)].id
        if recipe.layers.isEmpty { showMask = false }
    }

    func duplicateSelectedLayer() {
        guard let i = selectedLayerIndex else { return }
        var l = recipe.layers[i]
        l.id = UUID()
        l.name += " copy"
        recipe.layers.insert(l, at: i + 1)
        selectedLayerID = l.id
    }

    func updateSelectedLayer(_ change: (inout AdjustLayer) -> Void) {
        guard let i = selectedLayerIndex else { return }
        change(&recipe.layers[i])
    }

    // MARK: View ↔ source mapping (unbounded: gradient ends may lie outside the frame)

    func layerViewPoint(fromSource s: CGPoint, viewSize: CGSize) -> CGPoint? {
        guard let aspect = orientedAspect else { return nil }
        return viewPoint(fromFramed: recipe.geometry.framedPoint(fromSource: s, aspect: aspect),
                         viewSize: viewSize)
    }

    func layerSourcePoint(fromView p: CGPoint, viewSize: CGSize) -> CGPoint? {
        guard let aspect = orientedAspect,
              let n = framedNormalized(fromView: p, viewSize: viewSize) else { return nil }
        return recipe.geometry.sourcePoint(fromFramed: n, aspect: aspect)
    }

    // MARK: Keys

    /// M shows/hides the mask (and opens the layer tool if a frame has layers); in the layer
    /// tool ⌫ deletes the selected layer and Return / Escape leave the tool.
    func handleLayerKey(_ event: NSEvent) -> Bool {
        guard viewMode == .loupe, selection != nil,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if event.charactersIgnoringModifiers?.lowercased() == "m" {
            guard !recipe.layers.isEmpty else { return false }
            if event.type == .keyDown, !event.isARepeat {
                if tool != .mask {
                    tool = .mask
                    if selectedLayer == nil { selectedLayerID = recipe.layers.last?.id }
                    showMask = true
                } else {
                    showMask.toggle()
                }
            }
            return true
        }
        guard tool == .mask, event.type == .keyDown else { return false }
        switch event.keyCode {
        case 51 where !event.modifierFlags.contains(.command), 117: deleteSelectedLayer(); return true        // ⌫ / ⌦
        case 53 where maskPick != nil: maskPick = nil; return true
        case 36, 76, 53: tool = .none; return true              // Return / Enter / Esc
        default: return false
        }
    }
}
