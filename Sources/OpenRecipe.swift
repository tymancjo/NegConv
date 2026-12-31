import Foundation
import Observation

/// The open frame's recipe, one observed property per group of adjustments.
///
/// `AppModel.recipe` is a single value: a view that reads any part of it is redrawn on every slider
/// step. The menus, the toolbar and the inspector read it from here instead, so they are redrawn only
/// when their own part changes. Writing goes straight to `AppModel.recipe`, which stays the one
/// source of truth and updates this copy at once.
@MainActor
@Observable
final class OpenRecipe {
    @ObservationIgnored unowned let model: AppModel

    init(model: AppModel) { self.model = model }

    private var now = Parts()

    /// Separate stored properties, so each is tracked on its own.
    @MainActor
    @Observable
    final class Parts {
        var geometry = Geometry()
        var inversion = Inversion()
        var tone = Tone()
        var levels = Levels()
        var paper = Paper()
        var curves = Curves()
        var color = ColorMix()
        var presence = Presence()
        var blackWhite = BlackWhite()
        var sharpen = Sharpen()
        var spots: [Spot] = []
        var layers: [AdjustLayer] = []
        var meta = FrameMetadata()
        var source = SourceKind.negative
        var rawWhiteBalance: RawWhiteBalance?
        var denoise = Denoise()
        var grain = Grain()
        var toneSpace = InversionSpace.rec2020
        var shadowStyle = ShadowStyle.smart
        var removeFringes = false
        var rawVersion: String?
        var usesOwnDecode = false
        var isRenderable = false
        var raisesShadows = false
        init() {}
    }

    /// Take over a recipe; only parts that differ notify their views.
    func update(from r: EditRecipe) {
        func set<T: Equatable>(_ path: ReferenceWritableKeyPath<Parts, T>, _ v: T) {
            if now[keyPath: path] != v { now[keyPath: path] = v }
        }
        set(\.geometry, r.geometry)
        set(\.inversion, r.inversion)
        set(\.tone, r.tone)
        set(\.levels, r.tone.levels)
        set(\.paper, r.paper)
        set(\.curves, r.curves)
        set(\.color, r.color)
        set(\.presence, r.presence)
        set(\.blackWhite, r.blackWhite)
        set(\.sharpen, r.sharpen)
        set(\.spots, r.spots)
        set(\.layers, r.layers)
        set(\.meta, r.meta)
        set(\.source, r.source)
        set(\.rawWhiteBalance, r.rawWhiteBalance)
        set(\.denoise, r.denoise)
        set(\.grain, r.grain)
        set(\.toneSpace, r.toneSpace)
        set(\.shadowStyle, r.shadowStyle)
        set(\.removeFringes, r.removeFringes)
        set(\.rawVersion, r.rawVersion)
        set(\.usesOwnDecode, r.usesOwnDecode)
        set(\.isRenderable, r.isRenderable)
        set(\.raisesShadows, r.raisesShadows)
    }

    var geometry: Geometry { get { now.geometry } set { model.recipe.geometry = newValue } }
    var inversion: Inversion { get { now.inversion } set { model.recipe.inversion = newValue } }
    var tone: Tone { get { now.tone } set { model.recipe.tone = newValue } }
    var levels: Levels { get { now.levels } set { model.recipe.tone.levels = newValue } }
    var paper: Paper { get { now.paper } set { model.recipe.paper = newValue } }
    var curves: Curves { get { now.curves } set { model.recipe.curves = newValue } }
    var color: ColorMix { get { now.color } set { model.recipe.color = newValue } }
    var presence: Presence { get { now.presence } set { model.recipe.presence = newValue } }
    var blackWhite: BlackWhite { get { now.blackWhite } set { model.recipe.blackWhite = newValue } }
    var sharpen: Sharpen { get { now.sharpen } set { model.recipe.sharpen = newValue } }
    var spots: [Spot] { get { now.spots } set { model.recipe.spots = newValue } }
    var layers: [AdjustLayer] { get { now.layers } set { model.recipe.layers = newValue } }
    var meta: FrameMetadata { get { now.meta } set { model.recipe.meta = newValue } }
    var denoise: Denoise { get { now.denoise } set { model.recipe.denoise = newValue } }
    var grain: Grain { get { now.grain } set { model.recipe.grain = newValue } }
    var toneSpace: InversionSpace { get { now.toneSpace } set { model.recipe.toneSpace = newValue } }
    var shadowStyle: ShadowStyle { get { now.shadowStyle } set { model.recipe.shadowStyle = newValue } }
    var removeFringes: Bool { get { now.removeFringes } set { model.recipe.removeFringes = newValue } }

    var rawWhiteBalance: RawWhiteBalance? { now.rawWhiteBalance }
    var rawVersion: String? { now.rawVersion }
    var usesOwnDecode: Bool { now.usesOwnDecode }
    var source: SourceKind { now.source }
    var isPositive: Bool { now.source == .positive }
    var isWide: Bool { isPositive && now.toneSpace == .rec2020 }
    var isBlackWhite: Bool { isPositive && now.blackWhite.enabled }
    var isRenderable: Bool { now.isRenderable }
    var raisesShadows: Bool { now.raisesShadows }
}
