import CoreImage
import Foundation
import ImageIO

enum DecodeMode: Equatable {
    /// What NegConv uses: linear response, no tone curve, no sharpening/NR, fixed WB.
    case neutralLinear
    /// Apple's default rendering of the file. Only for comparing against the neutral decode.
    case appleDefault
}

struct DecodedRaw {
    let id = UUID()
    let url: URL
    /// Linear image in `RenderEngine.workingSpace`, origin at (0, 0), already rendered to
    /// memory, so later pipeline stages don't re-run the RAW decoder on every slider move.
    let image: CIImage
    let nativeSize: CGSize
    let scale: Float
    let camera: String
    let seconds: Double
    /// The camera's as-shot white balance, as CIRAWFilter reads it (Kelvin, tint).
    var asShotTemperature: Float = 5500
    var asShotTint: Float = 0
    /// The pixels behind `image` (shared, not a copy).
    var bitmap: CGImage?
    /// Colour fringes were measured (and corrected). nil: not asked for.
    var fringesFound: Bool?
    /// Noise-free copy for smart Shadows, once a frame needs it (ShadowCleaner).
    var clean: CIImage?

    func cleaned() async -> CIImage? {
        let image = image, bitmap = bitmap, scale = CGFloat(scale), url = url
        return await Task.detached(priority: .userInitiated) {
            ShadowCleaner.clean(image, bitmap: bitmap, scale: scale, iso: ShadowCleaner.iso(of: url))
        }.value
    }
}

enum RawDecodeError: LocalizedError {
    case unsupported(URL)
    case renderFailed(URL)

    var errorDescription: String? {
        switch self {
        case .unsupported(let url):
            return "macOS can't decode \(url.lastPathComponent). The camera may be too new for this "
                 + "version of macOS (RAW support arrives with system updates), or the file is damaged."
        case .renderFailed(let url): return "Rendering \(url.lastPathComponent) failed."
        }
    }
}

/// Owns the CIRAWFilter for the current file and serialises access to it.
/// Keeping one filter per file avoids re-parsing the RAW file when only settings change.
///
/// Decoding is camera-agnostic: Apple's RAW engine applies each camera's own colour matrix
/// (incl. Fujifilm X-Trans demosaicing), so the linear output feeds the same inversion maths.
actor RawDecoder {
    /// File extensions offered when opening a roll (lowercased). Whether a given camera body
    /// actually decodes depends on the macOS version — see `RawDecodeError.unsupported`.
    static let supportedExtensions: Set<String> = ["nef", "cr2", "cr3", "raf"]

    private var cachedURL: URL?
    private var cachedVersion: String?
    private var cachedFilter: CIRAWFilter?
    private var cachedCamera = "—"
    /// Full size and as-shot WB of the cached filter, captured before our settings overwrite them.
    private var cachedNativeSize = CGSize.zero
    private var cachedAsShot: (temperature: Float, tint: Float) = (5500, 0)

    /// The same for the frames of the current panorama.
    private var panoURL: URL?
    private var panoVersion: String?
    private var panoFilters: [URL: OpenFilter] = [:]

    /// `nativeSize` is read before anything is scaled: with decoder version 9 the filter reports a
    /// smaller one as soon as `scaleFactor` is set. Never read it from a filter in use.
    typealias OpenFilter = (filter: CIRAWFilter, asShot: (temperature: Float, tint: Float), nativeSize: CGSize)

    /// `version`: decoder version (see `RawVersions`), nil = macOS's default. It is set before anything
    /// else is read or set, because the other settings may depend on it.
    static func openFilter(_ url: URL, version: String? = nil) throws -> OpenFilter {
        guard let f = CIRAWFilter(imageURL: url) else { throw RawDecodeError.unsupported(url) }
        RawVersions.note(url, f)
        if let version, let v = RawVersions.closest(to: version, in: f.supportedDecoderVersions.map(\.rawValue)),
           v != f.decoderVersion.rawValue {
            f.decoderVersion = CIRAWDecoderVersion(rawValue: v)
        }
        return (f, (f.neutralTemperature, f.neutralTint), f.nativeSize)
    }

    func decode(url: URL,
                settings: DecodeSettings,
                mode: DecodeMode,
                maxLongEdge: CGFloat?) throws -> DecodedRaw {
        try Task.checkCancellation()        // superseded while waiting for the previous decode
        let start = Date()
        if Panorama.isPanorama(url) {
            if panoURL != url || panoVersion != settings.rawVersion {
                panoURL = url
                panoVersion = settings.rawVersion
                panoFilters = [:]
            }
            let p = try Self.panorama(url: url, settings: settings, maxLongEdge: maxLongEdge) { u, version in
                if let f = panoFilters[u] { return f }
                let f = try Self.openFilter(u, version: version)
                panoFilters[u] = f
                return f
            }
            return DecodedRaw(url: url, image: p.image, nativeSize: p.size, scale: Float(p.scale),
                              camera: Self.cameraModel(Panorama.metadataSource(url)),
                              seconds: Date().timeIntervalSince(start),
                              asShotTemperature: p.asShot.temperature, asShotTint: p.asShot.tint, bitmap: p.bitmap, fringesFound: p.fringes)
        }

        let raw = try FrameVersion.raw(url)
        let filter: CIRAWFilter
        let native: CGSize
        var asShot = cachedAsShot
        switch mode {
        case .neutralLinear:
            filter = try cachedNeutralFilter(for: raw, version: settings.rawVersion)
            asShot = cachedAsShot
            native = cachedNativeSize
            Self.configureNeutral(filter, settings, asShot: asShot)
        case .appleDefault:
            guard let fresh = CIRAWFilter(imageURL: raw) else { throw RawDecodeError.unsupported(raw) }
            filter = fresh
            if cachedURL != raw { cachedCamera = Self.cameraModel(raw) }
            asShot = (fresh.neutralTemperature, fresh.neutralTint)
            native = fresh.nativeSize
        }

        let longEdge = max(native.width, native.height)
        let scale: Float = {
            guard let maxLongEdge, longEdge > 0 else { return 1 }
            return Float(min(1, maxLongEdge / longEdge))
        }()
        filter.scaleFactor = scale

        guard var image = filter.outputImage else { throw RawDecodeError.renderFailed(url) }
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX,
                                                        y: -image.extent.minY))
        var fringes: Bool?
        if mode == .neutralLinear, settings.removeFringes == true {
            let p = try FringeCorrector.profiles(for: [raw])?.first
            try Task.checkCancellation()
            fringes = p != nil
            if let p { image = FringeCorrector.corrected(image, p, camera: cachedCamera) }
        }

        // Render once to a half-float bitmap in the working space ("freeze" the decode).
        guard let cg = RenderEngine.previewContext.createCGImage(
            image, from: image.extent,
            format: .RGBAh,
            colorSpace: RenderEngine.workingSpace,
            deferred: false
        ) else { throw RawDecodeError.renderFailed(url) }

        let frozen = CIImage(cgImage: cg, options: [.colorSpace: RenderEngine.workingSpace])

        return DecodedRaw(url: url,
                          image: frozen,
                          nativeSize: native,
                          scale: scale,
                          camera: cachedCamera,
                          seconds: Date().timeIntervalSince(start),
                          asShotTemperature: asShot.temperature,
                          asShotTint: asShot.tint,
                          bitmap: cg,
                          fringesFound: fringes)
    }

    // MARK: - Private

    private func cachedNeutralFilter(for url: URL, version: String?) throws -> CIRAWFilter {
        if url == cachedURL, version == cachedVersion, let cachedFilter { return cachedFilter }
        let (filter, asShot, nativeSize) = try Self.openFilter(url, version: version)
        cachedURL = url
        cachedVersion = version
        cachedFilter = filter
        cachedCamera = Self.cameraModel(url)
        cachedAsShot = asShot
        cachedNativeSize = nativeSize
        return filter
    }

    /// Full-resolution, NOT frozen linear image from a fresh filter — for export, so it can be
    /// rendered in full float precision and never shares state with the preview decoder.
    static func linearImage(url: URL, settings: DecodeSettings) throws -> CIImage {
        if Panorama.isPanorama(url) { return try panorama(url: url, settings: settings, maxLongEdge: nil).image }
        let url = try FrameVersion.raw(url)
        let (f, asShot, _) = try openFilter(url, version: settings.rawVersion)
        configureNeutral(f, settings, asShot: asShot)
        f.scaleFactor = 1
        guard let img = f.outputImage else { throw RawDecodeError.renderFailed(url) }
        let image = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX,
                                                          y: -img.extent.minY))
        guard settings.removeFringes == true, let p = try FringeCorrector.profiles(for: [url])?.first else { return image }
        return FringeCorrector.corrected(image, p, camera: cameraModel(url))
    }

    /// Small, frozen linear decode for measurements (roll analysis, roll base). Same neutral
    /// settings as the preview; Core Image's scaled RAW path keeps this fast.
    static func smallLinearImage(url: URL, settings: DecodeSettings, maxLongEdge: CGFloat) throws -> CIImage {
        if Panorama.isPanorama(url) { return try panorama(url: url, settings: settings, maxLongEdge: maxLongEdge).image }
        let url = try FrameVersion.raw(url)
        let p = settings.removeFringes == true ? try FringeCorrector.profiles(for: [url])?.first : nil
        return try frozenImage(url: url, settings: settings, scale: nil, maxLongEdge: maxLongEdge, fringes: p).image
    }

    /// One RAW file, linear and rendered to memory, at `scale` or fitted into `maxLongEdge`.
    /// Colour fringes are only removed with a profile (`fringes`), whatever the settings say.
    static func frozenImage(url: URL, settings: DecodeSettings, scale: Double?,
                            maxLongEdge: CGFloat = .infinity, fringes: FringeProfile? = nil,
                            open: (URL, String?) throws -> OpenFilter = openFilter) throws -> (image: CIImage, nativeSize: CGSize) {
        let (f, asShot, nativeSize) = try open(url, settings.rawVersion)
        configureNeutral(f, settings, asShot: asShot)
        var n = nativeSize
        f.scaleFactor = Float(scale ?? min(1, maxLongEdge / max(n.width, n.height, 1)))
        guard var img = f.outputImage else { throw RawDecodeError.renderFailed(url) }
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        if let fringes { img = FringeCorrector.corrected(img, fringes, camera: cameraModel(url)) }
        guard let cg = RenderEngine.previewContext.createCGImage(
            img, from: img.extent, format: .RGBAh,
            colorSpace: RenderEngine.workingSpace, deferred: false
        ) else { throw RawDecodeError.renderFailed(url) }
        // The picture comes out upright; make sure the size does too.
        if (cg.width > cg.height) != (n.width > n.height) { n = CGSize(width: n.height, height: n.width) }
        return (CIImage(cgImage: cg, options: [.colorSpace: RenderEngine.workingSpace]), n)
    }

    /// A panorama, stitched from its RAW frames in linear light and rendered to memory. All frames
    /// get the same white balance: with "as shot", the reference frame's.
    static func panorama(url: URL, settings: DecodeSettings, maxLongEdge: CGFloat?,
                         open: (URL, String?) throws -> OpenFilter = openFilter) throws
        -> (image: CIImage, bitmap: CGImage, size: CGSize, scale: Double, asShot: (temperature: Float, tint: Float),
            fringes: Bool?) {
        let pano = try Panorama.load(url)
        let urls = pano.urls(besides: url)
        for u in urls where !FileManager.default.fileExists(atPath: u.path) {
            throw PanoramaError.missing(u.lastPathComponent)
        }
        let scale = maxLongEdge.map { min(1, Double($0) / Double(max(pano.width, pano.height))) } ?? 1
        let asShot = try open(urls[pano.reference], settings.rawVersion).asShot
        var shared = settings
        if settings.asShot {
            shared.asShot = false
            shared.temperature = asShot.temperature
            shared.tint = asShot.tint
        }
        // Every frame is corrected before it is warped: the lens centre is somewhere else in each.
        let profiles = settings.removeFringes == true ? try FringeCorrector.profiles(for: urls) : nil
        let images = try urls.enumerated().map { i, u in
            try Task.checkCancellation()
            return try autoreleasepool { try frozenImage(url: u, settings: shared, scale: scale, fringes: profiles?[i], open: open).image }
        }
        guard let stitched = pano.stitched(images, scale: scale),
              let cg = RenderEngine.previewContext.createCGImage(
                stitched, from: stitched.extent, format: .RGBAh,
                colorSpace: RenderEngine.workingSpace, deferred: false)
        else { throw RawDecodeError.renderFailed(url) }
        return (CIImage(cgImage: cg, options: [.colorSpace: RenderEngine.workingSpace]), cg, pano.size, scale,
                (asShot.temperature, asShot.tint), settings.removeFringes == true ? profiles != nil : nil)
    }

    /// A linear decode: the output should be proportional to the light that hit the sensor.
    /// That is the precondition for transmittance = raw / base to mean anything physically.
    /// Positive (digital) frames get the very same linear decode — the look comes from the
    /// base curve in the tone stage — only their white balance is the camera's (`asShot`).
    private static func configureNeutral(_ f: CIRAWFilter, _ s: DecodeSettings,
                                         asShot: (temperature: Float, tint: Float)) {
        f.boostAmount = 0                 // 0 = linear response, no base tone curve
        f.shadowBias = 0
        f.localToneMapAmount = 0
        f.extendedDynamicRangeAmount = 0
        f.contrastAmount = 0
        f.detailAmount = 0
        f.sharpnessAmount = 0
        // Noise reduction only when a positive frame asks for it (DecodeSettings.forFrame).
        f.luminanceNoiseReductionAmount = min(max(s.luminanceNR, 0), 1)
        f.colorNoiseReductionAmount = min(max(s.colorNR, 0), 1)
        f.moireReductionAmount = 0
        f.isGamutMappingEnabled = false   // don't let Apple compress saturated colours
        f.isLensCorrectionEnabled = false
        f.isDraftModeEnabled = false

        f.neutralTemperature = s.asShot ? asShot.temperature : s.temperature
        f.neutralTint = s.asShot ? asShot.tint : s.tint
        f.exposure = s.exposureEV
    }

    static func cameraModel(_ url: URL) -> String {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
              let model = tiff[kCGImagePropertyTIFFModel] as? String
        else { return "—" }
        return model
    }
}
