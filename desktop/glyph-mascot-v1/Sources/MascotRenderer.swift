import AppKit
import MetalKit
import CoreText
import ImageIO
import UniformTypeIdentifiers
import simd

enum MascotVisualStyle: Int, CaseIterable {
    case pureInkDark = 0
    case pureInkLight = 1
    case accentColor = 2

    var label: String {
        switch self {
        case .pureInkDark: return "墨インク (白背景向け)"
        case .pureInkLight: return "白チョーク (暗背景向け)"
        case .accentColor: return "アクセント色インク"
        }
    }
}

enum MascotOutlineMode: Int, CaseIterable {
    case autoAdaptive = 0
    case softVeil = 1
    case alwaysOn = 2
    case off = 3

    var label: String {
        switch self {
        case .autoAdaptive: return "自動（薄影＋操作時輪郭）"
        case .softVeil: return "薄影のみ（文字主体）"
        case .alwaysOn: return "輪郭つねに表示"
        case .off: return "完全に文字のみ（OFF）"
        }
    }

    var shaderValue: Float {
        switch self {
        case .off: return 0.0
        case .softVeil: return 1.0
        case .autoAdaptive: return 2.0
        case .alwaysOn: return 3.0
        }
    }
}

enum MascotFontStyle: String, CaseIterable {
    case gothic
    case mincho
    case mono

    var label: String {
        switch self {
        case .gothic: return "ゴシック (Hiragino Sans)"
        case .mincho: return "明朝 (Hiragino Mincho)"
        case .mono: return "等幅 (Menlo Mono)"
        }
    }

    var postScriptName: String {
        switch self {
        case .gothic: return "HiraginoSans-W6"
        case .mincho: return "HiraMinProN-W6"
        case .mono: return "Menlo-Bold"
        }
    }

    func createCTFont(size: CGFloat) -> CTFont {
        let candidate = CTFontCreateWithName(postScriptName as CFString, size, nil)
        let actualName = CTFontCopyPostScriptName(candidate) as String
        if actualName == postScriptName || self == .gothic {
            return candidate
        }
        return CTFontCreateWithName("HiraginoSans-W6" as CFString, size, nil)
    }
}

struct MascotGlyphInstance {
    var atlasRect: SIMD4<Float>
    var ink: SIMD4<Float>
    var material: SIMD4<Float>
    var source: SIMD4<Float>
    var identity: SIMD4<UInt32>
}

struct MascotUniforms {
    var viewProjection: simd_float4x4
    var rotation: simd_float4x4
    var body: SIMD4<Float>
    var params: SIMD4<Float>
    var mode: SIMD4<UInt32>
    var wordSeeds: SIMD4<Float> = .zero
    var wordTime1: SIMD4<Float> = .zero
    var wordTime2: SIMD4<Float> = .zero
    var wordTime3: SIMD4<Float> = .zero
    var wordTime4: SIMD4<Float> = .zero
    var previousWordSeeds: SIMD4<Float> = .zero
    var previousWordTime1: SIMD4<Float> = .zero
    var previousWordTime2: SIMD4<Float> = .zero
    var previousWordTime3: SIMD4<Float> = .zero
    var previousWordTime4: SIMD4<Float> = .zero
    var styleParams: SIMD4<Float> = [0, 0, 28, 18]
    var accentColor: SIMD4<Float> = [0.22, 0.88, 1.0, 1.0]
    var juiceParams: SIMD4<Float> = .zero
    var meshFlags: SIMD4<UInt32> = .zero
    var atmosphereParams: SIMD4<Float> = .zero
}

final class MascotAtlas {
    static let cell = 64, columns = 32
    let device: MTLDevice
    var fontStyle: MascotFontStyle = .gothic
    var ids: [String: Int] = [:]
    var rows = 1
    var texture: MTLTexture!
    var bitmap: [UInt8] = []

    init(device: MTLDevice) { self.device = device }

    func setFontStyle(_ style: MascotFontStyle) {
        guard fontStyle != style else { return }
        fontStyle = style
        ids.removeAll()
    }

    func update(_ glyphs: [MetalGlyph]) throws {
        for glyph in glyphs where ids[glyph.text] == nil {
            guard ids.count < MetalMatter.maximumKinds else { throw MetalLabError.atlasFull }
            ids[glyph.text] = ids.count
        }
        rows = 1
        while rows * Self.columns < max(1, ids.count) { rows *= 2 }
        let width = Self.columns * Self.cell, height = rows * Self.cell
        bitmap = [UInt8](repeating: 0, count: width * height * 4)
        try bitmap.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(
                data: bytes.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { throw MetalLabError.bufferFailure }
            context.setAllowsAntialiasing(true)
            context.setShouldAntialias(true)
            let font = fontStyle.createCTFont(size: 42)
            for (text, index) in ids {
                let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
                let line = CTLineCreateWithAttributedString(string)
                let bounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
                let fit = min(1, 52 / max(1, max(bounds.width, bounds.height)))
                context.saveGState()
                context.translateBy(
                    x: CGFloat(index % Self.columns * Self.cell) + 32,
                    y: CGFloat(height - (index / Self.columns * Self.cell)) - 32
                )
                context.scaleBy(x: fit, y: fit)
                context.textMatrix = .identity
                context.textPosition = CGPoint(x: -bounds.midX, y: -bounds.midY)
                CTLineDraw(line, context)
                context.restoreGState()
            }
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead]
        guard let nextTexture = device.makeTexture(descriptor: descriptor) else { throw MetalLabError.bufferFailure }
        bitmap.withUnsafeBytes { bytes in
            nextTexture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes.baseAddress!, bytesPerRow: width * 4)
        }
        texture = nextTexture
    }

    func rectangle(_ text: String) -> SIMD4<Float> {
        let id = ids[text]!
        return [
            Float(id % Self.columns) / Float(Self.columns),
            Float(id / Self.columns) / Float(rows),
            1 / Float(Self.columns),
            1 / Float(rows),
        ]
    }
}

final class MascotRenderer: NSObject, MTKViewDelegate {
    static let gridCols = 28
    static let gridRows = 18
    static let ambientMorphDuration: Float = 25.0
    static let manualMorphDuration: Float = 2.0

    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary
    let groundShadowPipeline: MTLRenderPipelineState
    let silhouettePipeline: MTLRenderPipelineState
    let meshSilhouettePipeline: MTLRenderPipelineState
    let depthOnlySilhouettePipeline: MTLRenderPipelineState
    let depthOnlyMeshPipeline: MTLRenderPipelineState
    let glyphPipeline: MTLRenderPipelineState
    let depthWriteState: MTLDepthStencilState
    let depthReadState: MTLDepthStencilState
    let atlas: MascotAtlas
    weak var view: MTKView?
    var matter: MetalMatter
    var instanceBuffer: MTLBuffer!
    var partBuffer: MTLBuffer!
    var partCount: Int = 1
    var customModel: SculptedMeshModel?
    var customVertexBuffer: MTLBuffer?
    var customVertexCount: Int = 0
    var customSampleBuffer: MTLBuffer
    var prevCustomSampleBuffer: MTLBuffer
    var customSampleCount: UInt32 = 0
    var prevCustomSampleCount: UInt32 = 0
    var isCustomMeshActive: Bool = false
    var wasCustomMeshActive: Bool = false
    var glyphScaleMultiplier: Float = 1.0
    var currentMotifLabel: String { isCustomMeshActive ? (customModel?.displayTitle ?? matter.state.shape.label) : matter.state.shape.label }
    var currentMotifEnglish: String { isCustomMeshActive ? (customModel?.englishName ?? String(describing: matter.state.shape)) : String(describing: matter.state.shape) }
    var displayed: [MetalGlyph] = []
    var previousShape: MetalShape
    var switchedAt = -100.0
    var morphDuration: Float = 2.0
    var paused = false
    var hidden = false
    var style: MascotVisualStyle = .pureInkLight
    var outlineMode: MascotOutlineMode = .autoAdaptive
    var fontStyle: MascotFontStyle = .gothic
    var accentInk: MetalInk = .cyan
    var pokeBoost: Float = 0
    var feedBoost: Float = 0
    var petJoy: Float = 0
    var touchGlow: Float = 0
    var flowPhase: Float = 0
    var spinPhase: Float = 0
    var sleepFactor: Float = 0
    var idleSleepDelay: Double = 90.0
    private(set) var lastInteractionUptime: Double = ProcessInfo.processInfo.systemUptime
    private(set) var isSleeping: Bool = false
    private var forcedSleep: Bool = false
    var onSleepStateChanged: ((Bool) -> Void)?
    var lastTick: Double?
    var turnX: Float = 0.36, turnY: Float = -0.44, zoom: Float = 1.0
    var orbitVelY: Float = 0
    var orbitVelX: Float = 0
    var autoSwayTime: Float = 0
    var manualOrbitHoldUntil: Double = 0
    var autoSwayHoldSeconds: Double = 8.0
    var renderedScale: Float = 1
    var renderedFormation: Float = 0
    var renderedDistance: Float = 4.2
    var renderedSeedFocus: Float = 1
    var errorCount = 0
    var onFrame: (() -> Void)?
    private let creatureBank = MetalCreatureUniformBank()

    init(view: MTKView?, matter: MetalMatter, shaderURL: URL) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw MetalLabError.unavailableDevice
        }
        let options = MTLCompileOptions()
        options.fastMathEnabled = false
        let library = try device.makeLibrary(source: String(contentsOf: shaderURL, encoding: .utf8), options: options)

        let shadowDesc = MTLRenderPipelineDescriptor()
        shadowDesc.vertexFunction = library.makeFunction(name: "groundShadowVertex")
        shadowDesc.fragmentFunction = library.makeFunction(name: "groundShadowFragment")
        shadowDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        shadowDesc.colorAttachments[0].isBlendingEnabled = true
        shadowDesc.colorAttachments[0].rgbBlendOperation = .add
        shadowDesc.colorAttachments[0].alphaBlendOperation = .add
        shadowDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        shadowDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        shadowDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        shadowDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        shadowDesc.depthAttachmentPixelFormat = .depth32Float
        self.groundShadowPipeline = try device.makeRenderPipelineState(descriptor: shadowDesc)

        let silDesc = MTLRenderPipelineDescriptor()
        silDesc.vertexFunction = library.makeFunction(name: "silhouetteVertex")
        silDesc.fragmentFunction = library.makeFunction(name: "silhouetteFragment")
        silDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        silDesc.colorAttachments[0].isBlendingEnabled = true
        silDesc.colorAttachments[0].rgbBlendOperation = .add
        silDesc.colorAttachments[0].alphaBlendOperation = .add
        silDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        silDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        silDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        silDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        silDesc.depthAttachmentPixelFormat = .depth32Float
        self.silhouettePipeline = try device.makeRenderPipelineState(descriptor: silDesc)

        let meshSilDesc = MTLRenderPipelineDescriptor()
        meshSilDesc.vertexFunction = library.makeFunction(name: "meshSilhouetteVertex")
        meshSilDesc.fragmentFunction = library.makeFunction(name: "silhouetteFragment")
        meshSilDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        meshSilDesc.colorAttachments[0].isBlendingEnabled = true
        meshSilDesc.colorAttachments[0].rgbBlendOperation = .add
        meshSilDesc.colorAttachments[0].alphaBlendOperation = .add
        meshSilDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        meshSilDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        meshSilDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        meshSilDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        meshSilDesc.depthAttachmentPixelFormat = .depth32Float
        self.meshSilhouettePipeline = try device.makeRenderPipelineState(descriptor: meshSilDesc)

        let depthSilDesc = MTLRenderPipelineDescriptor()
        depthSilDesc.vertexFunction = library.makeFunction(name: "silhouetteVertex")
        depthSilDesc.fragmentFunction = nil
        depthSilDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        depthSilDesc.colorAttachments[0].writeMask = []
        depthSilDesc.depthAttachmentPixelFormat = .depth32Float
        self.depthOnlySilhouettePipeline = try device.makeRenderPipelineState(descriptor: depthSilDesc)

        let depthMeshDesc = MTLRenderPipelineDescriptor()
        depthMeshDesc.vertexFunction = library.makeFunction(name: "meshSilhouetteVertex")
        depthMeshDesc.fragmentFunction = nil
        depthMeshDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        depthMeshDesc.colorAttachments[0].writeMask = []
        depthMeshDesc.depthAttachmentPixelFormat = .depth32Float
        self.depthOnlyMeshPipeline = try device.makeRenderPipelineState(descriptor: depthMeshDesc)

        let glyphDesc = MTLRenderPipelineDescriptor()
        glyphDesc.vertexFunction = library.makeFunction(name: "glyphVertex")
        glyphDesc.fragmentFunction = library.makeFunction(name: "glyphFragment")
        glyphDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        glyphDesc.colorAttachments[0].isBlendingEnabled = true
        glyphDesc.colorAttachments[0].rgbBlendOperation = .add
        glyphDesc.colorAttachments[0].alphaBlendOperation = .add
        glyphDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        glyphDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        glyphDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        glyphDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        glyphDesc.depthAttachmentPixelFormat = .depth32Float
        self.glyphPipeline = try device.makeRenderPipelineState(descriptor: glyphDesc)

        let dwDesc = MTLDepthStencilDescriptor()
        dwDesc.depthCompareFunction = .lessEqual
        dwDesc.isDepthWriteEnabled = true
        guard let dw = device.makeDepthStencilState(descriptor: dwDesc) else { throw MetalLabError.bufferFailure }
        self.depthWriteState = dw

        let drDesc = MTLDepthStencilDescriptor()
        drDesc.depthCompareFunction = .lessEqual
        drDesc.isDepthWriteEnabled = false
        guard let dr = device.makeDepthStencilState(descriptor: drDesc) else { throw MetalLabError.bufferFailure }
        self.depthReadState = dr

        self.device = device
        self.queue = queue
        self.library = library
        self.view = view
        self.matter = matter
        self.previousShape = matter.state.shape
        self.atlas = MascotAtlas(device: device)
        let dummyStride = MemoryLayout<MascotSurfaceSample>.stride
        guard let dummySampleA = device.makeBuffer(length: dummyStride, options: .storageModeShared),
              let dummySampleB = device.makeBuffer(length: dummyStride, options: .storageModeShared) else {
            throw MetalLabError.bufferFailure
        }
        self.customSampleBuffer = dummySampleA
        self.prevCustomSampleBuffer = dummySampleB
        super.init()

        if let view {
            view.device = device
            view.wantsLayer = true
            view.layer?.isOpaque = false
            view.colorPixelFormat = .bgra8Unorm
            view.depthStencilPixelFormat = .depth32Float
            view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            view.clearDepth = 1.0
            view.sampleCount = 1
            view.preferredFramesPerSecond = 24
            view.autoResizeDrawable = false
            view.enableSetNeedsDisplay = false
            view.isPaused = true
            view.delegate = self
        }

        try rebuild()
        rebuildPartBuffer()
        renderedScale = currentGrowth()
        renderedFormation = formation()
        renderedSeedFocus = exp(-Float(max(0, displayed.count - 1)) / 18)
        renderedDistance = currentDistance(width: Float(view?.bounds.width ?? 400), height: Float(view?.bounds.height ?? 400))
        resize()
    }

    static func uniqueParts(for shape: MetalShape) -> [UInt32] {
        switch shape {
        case .sword: return [0, 7, 9]
        case .jellyfish: return [0, 24, 25, 26, 27, 28, 29, 30, 31]
        case .butterfly: return [0, 2, 3]
        case .tree: return [0, 1, 2, 9]
        case .saturn: return [0, 6]
        case .fish: return [0, 45, 58]
        case .bird: return [0, 16, 24, 28, 29, 58]
        case .snake: return [0, 58]
        default: return [0]
        }
    }

    func rebuildPartBuffer() {
        let parts = Self.uniqueParts(for: matter.state.shape)
        partCount = parts.count
        partBuffer = parts.withUnsafeBytes { bytes in
            device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
        }
    }

    func resize() {
        guard let view else { return }
        let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        view.drawableSize = CGSize(
            width: max(1, (view.bounds.width * scale).rounded()),
            height: max(1, (view.bounds.height * scale).rounded())
        )
        if paused && !hidden { view.draw() }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func rebuild() throws {
        displayed = matter.displayed()
        try atlas.update(displayed)
        let viewH = Float(max(1, view?.bounds.height ?? 340))
        let projectionScale = viewH / (2 * tan(Float.pi * 43 / 360))
        let distance = renderedDistance
        let scale = renderedScale
        let birthSize = 20 * 64 / 42 * distance / projectionScale
        let instances = displayed.map { glyph -> MascotGlyphInstance in
            let material = metalMaterial(glyph.id, matter.state.seed)
            let rgb = (glyph.ink ?? accentInk).rgb
            let phase = glyph.id == 0 ? 0 : metalUnit(UInt32(truncatingIfNeeded: glyph.id) &* 2_654_435_761 &+ matter.state.seed) * 2 * .pi
            let isContour: UInt32 = (glyph.id > 0 && (metalHash(UInt32(glyph.id) &* 2_654_435_761) % 100) < 28) ? 1 : 0
            return MascotGlyphInstance(
                atlasRect: atlas.rectangle(glyph.text),
                ink: [rgb.x, rgb.y, rgb.z, glyph.ink == nil ? 0 : 1],
                material: [material.x, material.y, Float(glyph.born), phase],
                source: [0, -1.9 / scale, 0, birthSize],
                identity: [UInt32(glyph.id), glyph.intakeSeed, UInt32(glyph.inputIndex), isContour]
            )
        }
        guard let next = instances.withUnsafeBytes({ bytes in
            device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
        }) else { throw MetalLabError.bufferFailure }
        instanceBuffer = next
    }

    func changeShape(_ shape: MetalShape, morphDuration: Float = MascotRenderer.manualMorphDuration) {
        wakeUp()
        guard shape != matter.state.shape || isCustomMeshActive else { return }
        wasCustomMeshActive = isCustomMeshActive
        prevCustomSampleBuffer = customSampleBuffer
        prevCustomSampleCount = customSampleCount
        isCustomMeshActive = false
        previousShape = matter.state.shape
        switchedAt = matter.state.time
        self.morphDuration = max(0.5, morphDuration)
        matter.state.shape = shape
        rebuildPartBuffer()
        if paused && !hidden { view?.draw() }
    }

    func applyCustomModel(_ model: SculptedMeshModel, morphDuration: Float = MascotRenderer.manualMorphDuration) {
        wakeUp()
        guard !model.vertices.isEmpty, !model.samples.isEmpty else { return }
        let nextVerts = model.vertices.withUnsafeBytes { bytes in
            device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
        }
        let nextSamples = model.samples.withUnsafeBytes { bytes in
            device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
        }
        guard let nextVerts, let nextSamples else { return }

        wasCustomMeshActive = isCustomMeshActive
        prevCustomSampleBuffer = customSampleBuffer
        prevCustomSampleCount = customSampleCount
        previousShape = matter.state.shape

        customModel = model
        customVertexBuffer = nextVerts
        customVertexCount = model.vertices.count
        customSampleBuffer = nextSamples
        customSampleCount = UInt32(model.samples.count)
        isCustomMeshActive = true
        accentInk = model.accentInk
        switchedAt = matter.state.time
        self.morphDuration = max(0.5, morphDuration)
        if paused && !hidden { view?.draw() }
    }

    func poke() {
        wakeUp()
        pokeBoost = 1.0
        if paused && !hidden { view?.draw() }
    }

    func triggerFeed() {
        wakeUp()
        feedBoost = 1.0
        if paused && !hidden { view?.draw() }
    }

    func triggerPet() {
        wakeUp()
        petJoy = min(1.0, max(petJoy, 0.45) + 0.35)
        if paused && !hidden { view?.draw() }
    }

    func wakeUp() {
        lastInteractionUptime = ProcessInfo.processInfo.systemUptime
        forcedSleep = false
        if isSleeping {
            isSleeping = false
            onSleepStateChanged?(false)
        }
    }

    func beginManualOrbit(now: Double = ProcessInfo.processInfo.systemUptime) {
        orbitVelY = 0
        orbitVelX = 0
        manualOrbitHoldUntil = now + autoSwayHoldSeconds
        wakeUp()
    }

    func applyManualOrbit(dy: Float, dx: Float, now: Double = ProcessInfo.processInfo.systemUptime) {
        turnY += dy
        turnX += dx // Unclamped for full 360-degree pitch inspection from above/below
        manualOrbitHoldUntil = now + autoSwayHoldSeconds
        wakeUp()
        if paused && !hidden { view?.draw() }
    }

    func endManualOrbit(velY: Float, velX: Float, now: Double = ProcessInfo.processInfo.systemUptime) {
        orbitVelY = max(-12.0, min(12.0, velY))
        orbitVelX = max(-12.0, min(12.0, velX))
        manualOrbitHoldUntil = now + autoSwayHoldSeconds
        wakeUp()
    }

    func stepManualOrbit(dt: Float, now: Double) {
        guard dt > 0 else { return }
        if abs(orbitVelY) > 0.004 || abs(orbitVelX) > 0.004 {
            turnY += orbitVelY * dt
            turnX += orbitVelX * dt
            let damp = exp(-dt * 4.2)
            orbitVelY *= damp
            orbitVelX *= damp
            if abs(orbitVelY) < 0.004 { orbitVelY = 0 }
            if abs(orbitVelX) < 0.004 { orbitVelX = 0 }
            if abs(orbitVelY) > 0.02 || abs(orbitVelX) > 0.02 {
                manualOrbitHoldUntil = max(manualOrbitHoldUntil, now + autoSwayHoldSeconds)
            }
        }
    }

    func forceSleep() {
        forcedSleep = true
        sleepFactor = 1.0
        if !isSleeping {
            isSleeping = true
            onSleepStateChanged?(true)
        }
        if paused && !hidden { view?.draw() }
    }

    func setStyle(_ style: MascotVisualStyle) {
        self.style = style
        if paused && !hidden { view?.draw() }
    }

    func setOutlineMode(_ mode: MascotOutlineMode) {
        self.outlineMode = mode
        if paused && !hidden { view?.draw() }
    }

    func setFontStyle(_ style: MascotFontStyle) {
        guard fontStyle != style else { return }
        fontStyle = style
        atlas.setFontStyle(style)
        try? rebuild()
        if paused && !hidden { view?.draw() }
    }

    func setPaused(_ pause: Bool) {
        paused = pause
        updateScheduling()
    }

    func setHidden(_ hide: Bool) {
        hidden = hide
        updateScheduling()
        if hide { view?.releaseDrawables() }
    }

    func updateScheduling() {
        lastTick = nil
        view?.isPaused = paused || hidden
    }

    private func currentGrowth() -> Float { 1 + 0.22 * log2(1 + Float(max(0, displayed.count - 1)) / 64) }
    private func formation() -> Float { 1 - exp(-sqrt(Float(max(0, displayed.count - 1)) / 30)) }

    private func currentDistance(width: Float, height: Float) -> Float {
        let scale = currentGrowth()
        let fit = max(1, 0.93 / max(0.1, width / max(1, height)))
        let mobiusFit: Float = matter.state.shape == .mobius ? 1 + 0.2 * renderedFormation : 1
        let original = (3.4 + (scale - 1) * 3.4 + 0.55 * renderedFormation) * fit * mobiusFit
        return max(original, minimumFramingDistance(scale: scale, formation: renderedFormation, width: width, height: height)) * zoom
    }

    private func minimumFramingDistance(scale: Float, formation: Float, width: Float, height: Float) -> Float {
        if isCustomMeshActive {
            let hasAtmosphere = (customModel?.atmosphere ?? .none) != .none
            let customRadius: Float = hasAtmosphere ? 1.68 : 1.54
            return MetalCameraFraming.minimumDistanceForRadius(
                customRadius,
                count: displayed.count,
                scale: scale,
                formation: formation,
                seedFocus: renderedSeedFocus,
                width: max(1, width),
                height: max(1, height)
            )
        }
        return MetalCameraFraming.minimumDistance(
            count: displayed.count, scale: scale, formation: formation, seedFocus: renderedSeedFocus,
            width: max(1, width), height: max(1, height),
            shape: matter.state.shape, previous: previousShape, sinceSwitch: Float(matter.state.time - switchedAt)
        )
    }

    private func buildUniforms(width: Float, height: Float) -> (MascotUniforms, MetalCreatureUniforms) {
        let t = Float(matter.state.time)
        let n = displayed.count
        let scale = renderedScale
        let distance = renderedDistance
        let angleX = turnX + 0.08 * sin(autoSwayTime * 0.045)
        let angleY = turnY + (isCustomMeshActive ? 0.50 * sin(spinPhase) : spinPhase)
        let rx = simd_float4x4(columns: ([1,0,0,0],[0,cos(angleX),sin(angleX),0],[0,-sin(angleX),cos(angleX),0],[0,0,0,1]))
        let ry = simd_float4x4(columns: ([cos(angleY),0,-sin(angleY),0],[0,1,0,0],[sin(angleY),0,cos(angleY),0],[0,0,0,1]))
        let rotation = rx * ry
        let aspect = max(0.1, width / max(1, height))
        let f = 1 / tan(Float.pi * 43 / 360)
        let near: Float = 0.1
        let far = MetalCameraFraming.farDistance(
            distance: distance, count: n, scale: scale, formation: renderedFormation,
            seedFocus: renderedSeedFocus, height: max(1, height),
            shape: matter.state.shape, previous: previousShape, sinceSwitch: Float(matter.state.time - switchedAt)
        )
        let projection = simd_float4x4(columns: ([f/aspect,0,0,0],[0,f,0,0],[0,0,far/(near-far),-1],[0,0,near*far/(near-far),0]))
        var translation = matrix_identity_float4x4
        translation.columns.3.z = -distance
        let density = min(1, max(0, (log2(Float(max(1, n))) - 4) / 5))
        let alignment = 0.98 * density * density * (3 - 2 * density)
        let baseSize = max(0.062, 0.112 / pow(max(1, Float(n) / 160), 0.08)) * glyphScaleMultiplier
        let projectionScale = max(1, height) / (2 * tan(Float.pi * 43 / 360))
        let size = baseSize + (104 * distance / projectionScale / scale - baseSize) * renderedSeedFocus
        let word = metalWordPhases(time: matter.state.time, seed: matter.state.seed)
        let previousWord = metalWordPhases(time: switchedAt, seed: matter.state.seed)
        let acc = accentInk.rgb
        let atmo: MascotAtmosphere = isCustomMeshActive ? (customModel?.atmosphere ?? .none) : .none
        let uniforms = MascotUniforms(
            viewProjection: projection * translation,
            rotation: rotation,
            body: [t, scale, renderedFormation, size],
            params: [distance, alignment, Float(switchedAt), 20 * 64 / 42 * distance / projectionScale],
            mode: [UInt32(matter.state.shape.rawValue), UInt32(previousShape.rawValue), UInt32(n), matter.state.seed],
            wordSeeds: word.a, wordTime1: word.b, wordTime2: word.c, wordTime3: word.d, wordTime4: word.e,
            previousWordSeeds: previousWord.a, previousWordTime1: previousWord.b, previousWordTime2: previousWord.c, previousWordTime3: previousWord.d, previousWordTime4: previousWord.e,
            styleParams: [Float(style.rawValue), outlineMode.shaderValue, Float(Self.gridCols), Float(Self.gridRows)],
            accentColor: [acc.x, acc.y, acc.z, morphDuration],
            juiceParams: [feedBoost, sleepFactor, touchGlow, flowPhase],
            meshFlags: [isCustomMeshActive ? 1 : 0, customSampleCount, wasCustomMeshActive ? 1 : 0, prevCustomSampleCount],
            atmosphereParams: [Float(atmo.rawValue), atmo == .none ? 0.0 : 1.0, 0, 0]
        )
        let rigUniforms = creatureBank.uniforms(
            shape: matter.state.shape, previous: previousShape,
            time: matter.state.time, switchedAt: switchedAt, seed: matter.state.seed
        )
        return (uniforms, rigUniforms)
    }

    private func encodePasses(into pass: MTLRenderPassDescriptor, width: Float, height: Float, command: MTLCommandBuffer) {
        var (uniforms, rigUniforms) = buildUniforms(width: width, height: height)
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.label = "Mascot Shadow, Silhouette & Glyphs"
        encoder.setCullMode(.none)

        // Pass 0: Soft ground contact shadow beneath floating creature
        encoder.setRenderPipelineState(groundShadowPipeline)
        encoder.setDepthStencilState(depthReadState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<MascotUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<MascotUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)

        // Pass 1: Strict 2-pass Depth Pre-Pass + frontmost silhouette shading (eliminates translucent overdraw shards)
        if isCustomMeshActive, let customVertexBuffer, customVertexCount > 0 {
            encoder.setRenderPipelineState(depthOnlyMeshPipeline)
            encoder.setDepthStencilState(depthWriteState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<MascotUniforms>.stride, index: 0)
            encoder.setVertexBuffer(customVertexBuffer, offset: 0, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: customVertexCount)

            if outlineMode != .off {
                encoder.setRenderPipelineState(meshSilhouettePipeline)
                encoder.setDepthStencilState(depthReadState)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<MascotUniforms>.stride, index: 0)
                encoder.setVertexBuffer(customVertexBuffer, offset: 0, index: 1)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<MascotUniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: customVertexCount)
            }
        } else if let partBuffer, partCount > 0 {
            let triCount = Self.gridCols * Self.gridRows * 6
            encoder.setRenderPipelineState(depthOnlySilhouettePipeline)
            encoder.setDepthStencilState(depthWriteState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<MascotUniforms>.stride, index: 0)
            encoder.setVertexBytes(&rigUniforms, length: MemoryLayout<MetalCreatureUniforms>.stride, index: 2)
            encoder.setVertexBuffer(partBuffer, offset: 0, index: 3)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: triCount, instanceCount: partCount)

            if outlineMode != .off {
                encoder.setRenderPipelineState(silhouettePipeline)
                encoder.setDepthStencilState(depthReadState)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<MascotUniforms>.stride, index: 0)
                encoder.setVertexBytes(&rigUniforms, length: MemoryLayout<MetalCreatureUniforms>.stride, index: 2)
                encoder.setVertexBuffer(partBuffer, offset: 0, index: 3)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<MascotUniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: triCount, instanceCount: partCount)
            }
        }

        encoder.setRenderPipelineState(glyphPipeline)
        encoder.setDepthStencilState(depthReadState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<MascotUniforms>.stride, index: 0)
        encoder.setVertexBuffer(instanceBuffer, offset: 0, index: 1)
        encoder.setVertexBytes(&rigUniforms, length: MemoryLayout<MetalCreatureUniforms>.stride, index: 2)
        encoder.setVertexBuffer(customSampleBuffer, offset: 0, index: 3)
        encoder.setVertexBuffer(prevCustomSampleBuffer, offset: 0, index: 4)
        encoder.setFragmentTexture(atlas.texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: displayed.count)
        encoder.endEncoding()
    }

    func draw(in view: MTKView) {
        guard !hidden else { return }
        let start = ProcessInfo.processInfo.systemUptime
        var dt = 0.0
        if !paused {
            if let previous = lastTick {
                dt = min(0.5, max(0, start - previous))
                matter.state.time += dt
            }
            lastTick = start
        }
        let easing = Float(1 - exp(-dt * 3.5))
        renderedScale += (currentGrowth() - renderedScale) * easing
        renderedFormation += (formation() - renderedFormation) * easing
        renderedSeedFocus += (exp(-Float(max(0, displayed.count - 1)) / 18) - renderedSeedFocus) * easing
        pokeBoost *= Float(exp(-dt * 1.6))
        if pokeBoost < 0.005 { pokeBoost = 0 }
        feedBoost *= Float(exp(-dt * 3.2))
        if feedBoost < 0.005 { feedBoost = 0 }
        petJoy *= Float(exp(-dt * 1.4))
        if petJoy < 0.005 { petJoy = 0 }

        let targetGlow = min(1.0, max(petJoy, pokeBoost))
        touchGlow += (targetGlow - touchGlow) * Float(1 - exp(-dt * 4.5))
        if touchGlow < 0.003 && targetGlow == 0 { touchGlow = 0 }

        if !paused {
            stepManualOrbit(dt: Float(dt), now: start)
            flowPhase += Float(dt) * (0.42 + 2.6 * petJoy + 2.4 * pokeBoost + 1.6 * feedBoost)
            if start >= manualOrbitHoldUntil && orbitVelY == 0 && orbitVelX == 0 {
                autoSwayTime += Float(dt)
                spinPhase += Float(dt) * (0.042 + 0.52 * petJoy + 0.68 * pokeBoost)
            }
        }

        let shouldSleep = forcedSleep || ((start - lastInteractionUptime) >= idleSleepDelay)
        if shouldSleep != isSleeping {
            isSleeping = shouldSleep
            onSleepStateChanged?(shouldSleep)
        }
        let targetSleep: Float = isSleeping ? 1.0 : 0.0
        sleepFactor += (targetSleep - sleepFactor) * Float(1 - exp(-dt * 2.2))
        if abs(sleepFactor - targetSleep) < 0.002 { sleepFactor = targetSleep }

        let bw = Float(max(1, view.bounds.width))
        let bh = Float(max(1, view.bounds.height))
        if paused {
            renderedDistance = currentDistance(width: bw, height: bh)
        } else {
            renderedDistance += (currentDistance(width: bw, height: bh) - renderedDistance) * easing
        }
        renderedDistance = max(renderedDistance, minimumFramingDistance(scale: renderedScale, formation: renderedFormation, width: bw, height: bh) * zoom)

        let age = matter.state.time - (matter.state.batches.last?.at ?? -100)
        let isOrbitActive = abs(orbitVelY) > 0.01 || abs(orbitVelX) > 0.01 || (manualOrbitHoldUntil - start) > (autoSwayHoldSeconds - 0.6)
        let preferred = isOrbitActive ? 60 : ((age < 3.8 || touchGlow > 0.03 || feedBoost > 0.03) ? 30 : 24)
        if view.preferredFramesPerSecond != preferred { view.preferredFramesPerSecond = preferred }

        guard let command = queue.makeCommandBuffer(),
              let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable else { return }
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].loadAction = .clear
        pass.depthAttachment.clearDepth = 1.0
        pass.depthAttachment.loadAction = .clear
        encodePasses(into: pass, width: bw, height: bh, command: command)
        command.present(drawable)
        command.addCompletedHandler { [weak self] completed in
            if completed.status == .error { DispatchQueue.main.async { self?.errorCount += 1 } }
        }
        command.commit()
        onFrame?()
    }

    /// Render a real Metal offscreen CGImage for PNG proofs and Specimen Cards.
    func renderOffscreenCGImage(width: Int = 640, height: Int = 640, backdropRGB: (CGFloat, CGFloat, CGFloat)? = nil) throws -> CGImage {
        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        colorDesc.storageMode = .shared
        colorDesc.usage = [.renderTarget, .shaderRead]
        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
        depthDesc.storageMode = .private
        depthDesc.usage = [.renderTarget]
        guard let colorTex = device.makeTexture(descriptor: colorDesc),
              let depthTex = device.makeTexture(descriptor: depthDesc),
              let command = queue.makeCommandBuffer() else { throw MetalLabError.bufferFailure }

        renderedScale = currentGrowth()
        renderedFormation = formation()
        renderedSeedFocus = exp(-Float(max(0, displayed.count - 1)) / 18)
        renderedDistance = currentDistance(width: Float(width), height: Float(height))

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = colorTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.depthAttachment.texture = depthTex
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1.0

        encodePasses(into: pass, width: Float(width), height: Float(height), command: command)
        command.commit()
        command.waitUntilCompleted()
        if command.status == .error { throw MetalLabError.bufferFailure }

        var raw = [UInt8](repeating: 0, count: width * height * 4)
        colorTex.getBytes(&raw, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)

        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let provider = CGDataProvider(data: Data(raw) as CFData),
              let fgImage = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: cs, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            throw MetalLabError.bufferFailure
        }

        if let bg = backdropRGB {
            guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw MetalLabError.bufferFailure
            }
            ctx.setFillColor(red: bg.0, green: bg.1, blue: bg.2, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.draw(fgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let composed = ctx.makeImage() else { throw MetalLabError.bufferFailure }
            return composed
        }
        return fgImage
    }

    private func writePNG(_ image: CGImage, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw MetalLabError.bufferFailure
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw MetalLabError.bufferFailure }
    }

    /// Render a real Metal offscreen PNG (with optional light/dark backing composite) for visual proof.
    func renderOffscreenPNG(to url: URL, width: Int = 640, height: Int = 640, backdropRGB: (CGFloat, CGFloat, CGFloat)? = nil) throws {
        let image = try renderOffscreenCGImage(width: width, height: height, backdropRGB: backdropRGB)
        try writePNG(image, to: url)
    }

    /// Exports a 1080x1350 museum-style specimen card PNG featuring the live Metal render and today's eaten words.
    func exportSpecimenCard(to url: URL, eatenToday: Int, visitedShapes: [MetalShape], motifTrail: [String] = []) throws {
        let cardW = 1080
        let cardH = 1350
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: cardW,
            height: cardH,
            bitsPerComponent: 8,
            bytesPerRow: cardW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw MetalLabError.bufferFailure }

        let lightPaper = (style == .pureInkDark)
        let creatureImage = try renderOffscreenCGImage(width: 880, height: 880, backdropRGB: nil)
        let acc = accentInk.rgb
        let accentCG = lightPaper
            ? CGColor(red: 0.08, green: 0.10, blue: 0.14, alpha: 1.0)
            : CGColor(red: CGFloat(acc.x), green: CGFloat(acc.y), blue: CGFloat(acc.z), alpha: 1.0)

        // Museum card background (warm editorial paper for dark ink, deep slate for chalk/glass)
        if lightPaper {
            ctx.setFillColor(red: 0.961, green: 0.957, blue: 0.937, alpha: 1.0)
        } else {
            ctx.setFillColor(red: 0.032, green: 0.041, blue: 0.068, alpha: 1.0)
        }
        ctx.fill(CGRect(x: 0, y: 0, width: cardW, height: cardH))

        // Outer & inner hairline architectural frame
        ctx.setStrokeColor(red: lightPaper ? 0 : 1, green: lightPaper ? 0 : 1, blue: lightPaper ? 0 : 1, alpha: lightPaper ? 0.14 : 0.16)
        ctx.setLineWidth(2)
        ctx.stroke(CGRect(x: 36, y: 36, width: cardW - 72, height: cardH - 72))

        // Header divider & specimen stage frame
        let stageRect = CGRect(x: 100, y: 310, width: 880, height: 880)
        if lightPaper {
            ctx.setFillColor(red: 0.985, green: 0.983, blue: 0.972, alpha: 1.0)
        } else {
            ctx.setFillColor(red: 0.045, green: 0.058, blue: 0.095, alpha: 1.0)
        }
        ctx.fill(stageRect)
        ctx.setStrokeColor(red: lightPaper ? 0 : 1, green: lightPaper ? 0 : 1, blue: lightPaper ? 0 : 1, alpha: 0.12)
        ctx.setLineWidth(1.5)
        ctx.stroke(stageRect)

        // Subtle crosshairs inside the specimen stage
        ctx.setStrokeColor(red: lightPaper ? 0 : 1, green: lightPaper ? 0 : 1, blue: lightPaper ? 0 : 1, alpha: 0.06)
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: stageRect.midX, y: stageRect.minY + 24))
        ctx.addLine(to: CGPoint(x: stageRect.midX, y: stageRect.maxY - 24))
        ctx.move(to: CGPoint(x: stageRect.minX + 24, y: stageRect.midY))
        ctx.addLine(to: CGPoint(x: stageRect.maxX - 24, y: stageRect.midY))
        ctx.strokePath()

        // Draw offscreen creature render inside stage
        ctx.draw(creatureImage, in: stageRect)

        // Accent color strip above footer
        ctx.setFillColor(accentCG)
        ctx.fill(CGRect(x: 100, y: 288, width: 64, height: 5))

        let drawText: (String, CGPoint, CGFloat, Bool, NSColor) -> Void = { text, origin, size, bold, color in
            let font = bold ? self.fontStyle.createCTFont(size: size) : CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
            let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
            let line = CTLineCreateWithAttributedString(attr)
            ctx.saveGState()
            ctx.textMatrix = .identity
            ctx.textPosition = origin
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }

        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        let stamp = fmt.string(from: Date())
        let shapeNo = isCustomMeshActive ? "SDF" : String(format: "%02d", matter.state.shape.rawValue + 1)

        // Top metadata bar (CGContext y=0 is bottom)
        let metaColor = lightPaper ? NSColor(white: 0.22, alpha: 0.9) : NSColor(white: 0.88, alpha: 0.9)
        let stampColor = lightPaper ? NSColor(white: 0.42, alpha: 0.85) : NSColor(white: 0.65, alpha: 0.85)
        drawText("GLYPH MATTER // SPECIMEN \(shapeNo)", CGPoint(x: 72, y: 1244), 22, false, metaColor)
        drawText(stamp, CGPoint(x: 785, y: 1244), 20, false, stampColor)

        // Main Japanese + English creature title
        let titleColor = lightPaper
            ? NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.14, alpha: 1.0)
            : NSColor(calibratedRed: 0.96, green: 0.97, blue: 0.99, alpha: 1.0)
        drawText("\(currentMotifLabel)  —  \(currentMotifEnglish.uppercased())", CGPoint(x: 100, y: 236), 44, true, titleColor)

        // Subtitle: Font + Style
        let subColor = lightPaper
            ? NSColor(calibratedRed: 0.28, green: 0.34, blue: 0.44, alpha: 0.95)
            : NSColor(calibratedRed: CGFloat(acc.x), green: CGFloat(acc.y), blue: CGFloat(acc.z), alpha: 0.92)
        drawText("\(style.label)  /  \(fontStyle.label)", CGPoint(x: 100, y: 194), 20, false, subColor)

        // Session metamorphosis trail
        let rawTrail = motifTrail.isEmpty ? visitedShapes.map(\.label) : motifTrail
        let recentTrail = rawTrail.suffix(6)
        let trailPrefix = rawTrail.count > 6 ? "… → " : ""
        let trailBody = recentTrail.isEmpty ? currentMotifLabel : recentTrail.joined(separator: " → ")
        let trailColor = lightPaper ? NSColor(white: 0.30, alpha: 0.92) : NSColor(white: 0.78, alpha: 0.92)
        drawText("TRAIL: \(trailPrefix)\(trailBody)", CGPoint(x: 100, y: 152), 18, true, trailColor)

        // Corpus strip: recent non-seed characters digested today
        let corpusChars = displayed.filter { $0.id > 0 }.prefix(28).map(\.text).joined()
        let corpusText = corpusChars.isEmpty ? "（まだ言葉は食べていません）" : corpusChars
        let corpusColor = lightPaper ? NSColor(white: 0.26, alpha: 0.9) : NSColor(white: 0.82, alpha: 0.9)
        drawText("CORPUS: \(corpusText)", CGPoint(x: 100, y: 114), 19, true, corpusColor)

        // Bottom KPI row
        let formsCount = max(visitedShapes.count, Set(motifTrail).count)
        let statsText = "GATHERED: \(eatenToday) 文字   |   ACTIVE GLYPHS: \(displayed.count)   |   FORMS: \(formsCount)"
        let kpiColor = lightPaper ? NSColor(white: 0.40, alpha: 0.9) : NSColor(white: 0.62, alpha: 0.9)
        drawText(statsText, CGPoint(x: 100, y: 68), 19, false, kpiColor)

        guard let cardImage = ctx.makeImage() else { throw MetalLabError.bufferFailure }
        try writePNG(cardImage, to: url)
    }
}
