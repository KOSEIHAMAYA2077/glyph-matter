import AppKit
import MetalKit
import UniformTypeIdentifiers

final class MascotPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class MascotCanvas: MTKView {
    var onPoke: (() -> Void)?
    var onPet: ((Float, Float) -> Void)?
    var onDoubleClick: (() -> Void)?
    var onOrbitBegin: (() -> Void)?
    var onOrbit: ((Float, Float) -> Void)?
    var onOrbitEnd: ((Float, Float) -> Void)?
    var onZoom: ((Float) -> Void)?
    var contextMenuProvider: (() -> NSMenu)?

    private var dragStartScreen: NSPoint = .zero
    private var windowStartOrigin: NSPoint = .zero
    private var totalDragDistance: CGFloat = 0
    private var isMovingWindow = false
    private var lastDragTime: TimeInterval = 0
    private var orbitVelY: Float = 0
    private var orbitVelX: Float = 0
    private var trackingArea: NSTrackingArea?
    private var lastPetAt: TimeInterval = 0

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPetAt >= 0.09 else { return }
        lastPetAt = now
        onPet?(Float(event.deltaX) * 0.0022, Float(event.deltaY) * 0.0022)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        dragStartScreen = NSEvent.mouseLocation
        windowStartOrigin = window?.frame.origin ?? .zero
        totalDragDistance = 0
        isMovingWindow = event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command)
        lastDragTime = ProcessInfo.processInfo.systemUptime
        orbitVelY = 0
        orbitVelX = 0
        if !isMovingWindow {
            onOrbitBegin?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let now = NSEvent.mouseLocation
        let dx = now.x - dragStartScreen.x
        let dy = now.y - dragStartScreen.y
        totalDragDistance = max(totalDragDistance, hypot(dx, dy))

        if isMovingWindow || event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command) {
            if let win = window {
                win.setFrameOrigin(NSPoint(x: windowStartOrigin.x + dx, y: windowStartOrigin.y + dy))
            }
        } else {
            let nowTime = ProcessInfo.processInfo.systemUptime
            let dt = Float(max(0.006, min(0.08, nowTime - lastDragTime)))
            let dYaw = Float(event.deltaX) * 0.0095
            let dPitch = Float(event.deltaY) * 0.0095
            orbitVelY = max(-12.0, min(12.0, orbitVelY * 0.45 + (dYaw / dt) * 0.55))
            orbitVelX = max(-12.0, min(12.0, orbitVelX * 0.45 + (dPitch / dt) * 0.55))
            lastDragTime = nowTime
            onOrbit?(dYaw, dPitch)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if totalDragDistance < 4 {
            if event.clickCount >= 2 {
                onDoubleClick?()
            } else {
                onPoke?()
            }
        } else if !isMovingWindow {
            let dtSinceDrag = ProcessInfo.processInfo.systemUptime - lastDragTime
            if dtSinceDrag < 0.12 {
                onOrbitEnd?(orbitVelY, orbitVelX)
            } else {
                onOrbitEnd?(0, 0)
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = contextMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        onZoom?(Float(event.scrollingDeltaY) * 0.002)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            onDoubleClick?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func layout() {
        super.layout()
        (delegate as? MascotRenderer)?.resize()
    }
}

final class MascotAppDelegate: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    var panel: MascotPanel!
    var canvas: MascotCanvas!
    var inputPill: NSVisualEffectView!
    var inputField: NSTextField!
    var statusBadge: NSTextField!
    var sleepBadge: NSTextField!
    var statusItem: NSStatusItem!
    var renderer: MascotRenderer!
    var soundEngine = MascotSoundEngine()
    var vertexClient = VertexModelerClient()
    var savedMenuEntries: [SavedSculptureEntry] = []
    var lastSculptPromptText: String = ""
    var association = AmbientAssociationEngine(initialShape: .jellyfish, initialInk: .cyan)
    var watcher: FileDeltaWatcher?
    var enterBridge = GlobalEnterBridge()
    var enterSyncEnabled = false
    var watchEnabled = true
    var clickThrough = false
    var eatenTodayCount: Int = 0
    var visitedShapes: Set<MetalShape> = [.jellyfish]
    var visitedMotifs: Set<String> = ["クラゲ"]
    var sessionTrail: [String] = ["クラゲ"]
    var sceneBuffer = SceneWritingBuffer()
    var cooldownQueue = AmbientSceneCooldownQueue()
    var isAmbientRequestInFlight: Bool = false
    var sceneIdleTimer: Timer?
    var privacyKeywordsOnly: Bool = {
        if UserDefaults.standard.object(forKey: "mascotPrivacyKeywordsOnly") != nil {
            return UserDefaults.standard.bool(forKey: "mascotPrivacyKeywordsOnly")
        }
        return true
    }()
    lazy var watchFileURL: URL = {
        if let arg = argument("--watch-file") {
            return URL(fileURLWithPath: arg)
        }
        if let savedPath = UserDefaults.standard.string(forKey: "mascotWatchFilePath") {
            let url = URL(fileURLWithPath: savedPath)
            if FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) {
                return url
            }
        }
        return Self.defaultWatchFileURL()
    }()
    var currentSize: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: "mascotWindowSize")
        return saved >= 220 ? CGFloat(min(680, max(220, saved))) : 460
    }()
    var glyphScale: Float = {
        let saved = UserDefaults.standard.double(forKey: "mascotGlyphScale")
        return saved >= 0.4 ? Float(min(1.5, max(0.60, saved))) : 0.90
    }()
    var outlineMode: MascotOutlineMode = {
        if UserDefaults.standard.object(forKey: "mascotOutlineMode") != nil {
            return MascotOutlineMode(rawValue: UserDefaults.standard.integer(forKey: "mascotOutlineMode")) ?? .autoAdaptive
        }
        return .autoAdaptive
    }()
    var fontStyle: MascotFontStyle = {
        if UserDefaults.standard.object(forKey: "mascotFontStyle") != nil {
            let idx = UserDefaults.standard.integer(forKey: "mascotFontStyle")
            let all = MascotFontStyle.allCases
            if idx >= 0 && idx < all.count { return all[idx] }
        }
        return .gothic
    }()
    var sizePanel: NSPanel?
    var windowSizeSlider: NSSlider?
    var windowSizeLabel: NSTextField?
    var glyphScaleSlider: NSSlider?
    var glyphScaleLabel: NSTextField?

    let arguments: [String]

    init(arguments: [String]) {
        self.arguments = arguments
        super.init()
    }

    private func argument(_ name: String) -> String? {
        guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
        return arguments[i + 1]
    }

    private static func defaultWatchFileURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("org.glyphmatter.mascot.v1", isDirectory: true)
        return appSupport.appendingPathComponent("scratchpad.md")
    }

    private static func seedInitialMatter() -> MetalMatter {
        var matter = MetalMatter()
        let seedText = "深い海の底で透明なクラゲがゆらゆらと漂い言葉の気配が静かな輪郭を結んでいく"
        _ = matter.add(seedText, repeatCount: 30, ink: .cyan)
        matter.state.shape = .jellyfish
        matter.state.time = 12.0
        return matter
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let outDir = argument("--verify-png") {
            runHeadlessVerification(outputDir: URL(fileURLWithPath: outDir, isDirectory: true))
            return
        }
        if let queryText = argument("--verify-vertex-png"),
           let idx = arguments.firstIndex(of: "--verify-vertex-png"),
           idx + 2 < arguments.count {
            let outPath = arguments[idx + 2]
            runLiveVertexVerification(text: queryText, outputURL: URL(fileURLWithPath: outPath))
            return
        }

        NSApp.setActivationPolicy(.regular)
        setupMenuBar()
        setupFloatingPanel()
        setupWatcher()
    }

    private func runLiveVertexVerification(text: String, outputURL: URL) {
        do {
            guard let shaderURL = Bundle.main.url(forResource: "MascotGlyphs", withExtension: "metal")
                ?? findLocalShaderURL() else {
                throw MetalLabError.missingShader
            }
            let sem = DispatchSemaphore(value: 0)
            var fetchedBP: SDFBlueprint?
            var fetchErr: Error?
            vertexClient.requestBlueprint(for: text, bypassCooldown: true, forceNewVariant: false) { result in
                switch result {
                case .success(let bp): fetchedBP = bp
                case .failure(let err): fetchErr = err
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 30)
            if let fetchErr { throw fetchErr }
            guard let bp = fetchedBP,
                  let model = ProceduralSDFModeler.buildModel(from: bp) else {
                throw VertexModelerError.emptyBlueprint
            }

            var matter = MetalMatter()
            _ = matter.add(text + " " + bp.motif + "の造形が静かに浮かぶ", repeatCount: 64, ink: model.accentInk)
            matter.state.time = 18.0
            let r = try MascotRenderer(view: nil, matter: matter, shaderURL: shaderURL)
            r.style = .pureInkDark
            r.outlineMode = .off
            r.applyCustomModel(model)
            r.switchedAt = -100
            r.turnX = 0.16
            r.turnY = -0.28
            try r.renderOffscreenPNG(to: outputURL, backdropRGB: (0.98, 0.98, 0.97))
            print("VERTEX_VERIFY_OK: motif=\(model.displayTitle) english=\(model.englishName) vertices=\(model.vertices.count) samples=\(model.samples.count) out=\(outputURL.path)")
            NSApp.terminate(nil)
        } catch {
            fputs("VERTEX_VERIFY_FAILED: \(error)\n", stderr)
            exit(1)
        }
    }

    private func runHeadlessVerification(outputDir: URL) {
        do {
            guard let shaderURL = Bundle.main.url(forResource: "MascotGlyphs", withExtension: "metal")
                ?? findLocalShaderURL() else {
                throw MetalLabError.missingShader
            }
            let matter = Self.seedInitialMatter()
            let r = try MascotRenderer(view: nil, matter: matter, shaderURL: shaderURL)
            r.style = .pureInkDark
            r.outlineMode = .off
            r.accentInk = .cyan
            try r.renderOffscreenPNG(to: outputDir.appendingPathComponent("jellyfish-transparent.png"), backdropRGB: nil)
            try r.renderOffscreenPNG(to: outputDir.appendingPathComponent("jellyfish-on-light.png"), backdropRGB: (0.97, 0.97, 0.96))

            r.changeShape(.bird)
            r.switchedAt = -100
            r.style = .pureInkLight
            r.outlineMode = .off
            r.turnY = -0.35
            try r.renderOffscreenPNG(to: outputDir.appendingPathComponent("bird-on-dark.png"), backdropRGB: (0.09, 0.11, 0.15))

            r.changeShape(.butterfly)
            r.switchedAt = -100
            r.style = .pureInkDark
            r.outlineMode = .off
            r.accentInk = .pink
            r.turnX = 0.25
            try r.renderOffscreenPNG(to: outputDir.appendingPathComponent("butterfly-on-light.png"), backdropRGB: (0.96, 0.96, 0.95))

            r.setFontStyle(.mincho)
            r.changeShape(.jellyfish)
            r.switchedAt = -100
            r.style = .pureInkLight
            r.outlineMode = .off
            r.accentInk = .cyan
            r.turnX = 0.12
            r.turnY = -0.22
            try r.renderOffscreenPNG(to: outputDir.appendingPathComponent("jellyfish-mincho.png"), backdropRGB: (0.08, 0.10, 0.14))

            r.style = .pureInkDark
            try r.exportSpecimenCard(
                to: outputDir.appendingPathComponent("specimen-card.png"),
                eatenToday: 128,
                visitedShapes: [.jellyfish, .bird, .butterfly],
                motifTrail: ["クラゲ", "雨の駅", "傘", "猫"]
            )

            if let coffee = ProceduralSDFModeler.buildModel(from: ProceduralSDFModeler.builtinBlueprints[0]) {
                r.setFontStyle(.gothic)
                r.applyCustomModel(coffee)
                r.switchedAt = -100
                r.style = .pureInkDark
                r.outlineMode = .off
                r.turnX = 0.22
                r.turnY = -0.35
                try r.renderOffscreenPNG(to: outputDir.appendingPathComponent("coffee-cup-sdf.png"), backdropRGB: (0.98, 0.98, 0.97))

                r.style = .pureInkLight
                r.outlineMode = .softVeil
                try r.renderOffscreenPNG(to: outputDir.appendingPathComponent("coffee-cup-outline-on.png"), backdropRGB: (0.24, 0.34, 0.25))
            }
            if let cat = ProceduralSDFModeler.buildModel(from: ProceduralSDFModeler.builtinBlueprints[1]) {
                r.setFontStyle(.mincho)
                r.applyCustomModel(cat)
                r.switchedAt = -100
                r.style = .pureInkLight
                r.outlineMode = .off
                r.turnX = 0.10
                r.turnY = -0.24
                try r.renderOffscreenPNG(to: outputDir.appendingPathComponent("cat-sdf.png"), backdropRGB: (0.08, 0.10, 0.14))
            }
            print("Exported 9 GPU verification PNGs to \(outputDir.path)")
            NSApp.terminate(nil)
        } catch {
            fputs("Headless verification failed: \(error)\n", stderr)
            exit(1)
        }
    }

    private func findLocalShaderURL() -> URL? {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let local = cwd.appendingPathComponent("Sources/MascotGlyphs.metal")
        return FileManager.default.fileExists(atPath: local.path) ? local : nil
    }

    private func setupFloatingPanel() {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let frame = NSRect(
            x: visible.maxX - currentSize - 28,
            y: visible.minY + 28,
            width: currentSize,
            height: currentSize
        )

        panel = MascotPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false

        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = container

        canvas = MascotCanvas(frame: container.bounds)
        canvas.autoresizingMask = [.width, .height]
        container.addSubview(canvas)

        // Sleek floating input pill (hidden until double-click or menu action)
        inputPill = NSVisualEffectView(frame: .zero)
        inputPill.translatesAutoresizingMaskIntoConstraints = false
        inputPill.material = .hudWindow
        inputPill.state = .active
        inputPill.blendingMode = .withinWindow
        inputPill.wantsLayer = true
        inputPill.layer?.cornerRadius = 14
        inputPill.layer?.borderWidth = 1
        inputPill.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        inputPill.isHidden = true
        container.addSubview(inputPill)

        inputField = NSTextField()
        inputField.translatesAutoresizingMaskIntoConstraints = false
        inputField.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        inputField.textColor = .white
        inputField.backgroundColor = .clear
        inputField.isBordered = false
        inputField.isBezeled = false
        inputField.focusRingType = .none
        inputField.placeholderString = "言葉を食べさせる… [Enter]"
        inputField.delegate = self
        inputField.target = self
        inputField.action = #selector(submitInput)
        inputPill.addSubview(inputField)

        statusBadge = NSTextField(labelWithString: "")
        statusBadge.translatesAutoresizingMaskIntoConstraints = false
        statusBadge.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        statusBadge.textColor = NSColor.white.withAlphaComponent(0.88)
        statusBadge.backgroundColor = NSColor.black.withAlphaComponent(0.55)
        statusBadge.drawsBackground = true
        statusBadge.isBezeled = false
        statusBadge.wantsLayer = true
        statusBadge.layer?.cornerRadius = 8
        statusBadge.layer?.masksToBounds = true
        statusBadge.alignment = .center
        statusBadge.isHidden = true
        container.addSubview(statusBadge)

        sleepBadge = NSTextField(labelWithString: "  z z Z  ")
        sleepBadge.translatesAutoresizingMaskIntoConstraints = false
        sleepBadge.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        sleepBadge.textColor = NSColor(calibratedRed: 0.78, green: 0.87, blue: 1.0, alpha: 0.92)
        sleepBadge.backgroundColor = NSColor.black.withAlphaComponent(0.42)
        sleepBadge.drawsBackground = true
        sleepBadge.isBezeled = false
        sleepBadge.wantsLayer = true
        sleepBadge.layer?.cornerRadius = 8
        sleepBadge.layer?.masksToBounds = true
        sleepBadge.alignment = .center
        sleepBadge.isHidden = true
        container.addSubview(sleepBadge)

        NSLayoutConstraint.activate([
            inputPill.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            inputPill.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            inputPill.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            inputPill.heightAnchor.constraint(equalToConstant: 34),

            inputField.leadingAnchor.constraint(equalTo: inputPill.leadingAnchor, constant: 12),
            inputField.trailingAnchor.constraint(equalTo: inputPill.trailingAnchor, constant: -12),
            inputField.centerYAnchor.constraint(equalTo: inputPill.centerYAnchor),

            statusBadge.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            statusBadge.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),

            sleepBadge.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            sleepBadge.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
        ])

        do {
            guard let shaderURL = Bundle.main.url(forResource: "MascotGlyphs", withExtension: "metal")
                ?? findLocalShaderURL() else {
                throw MetalLabError.missingShader
            }
            let matter = Self.seedInitialMatter()
            let initialStyle: MascotVisualStyle
            if UserDefaults.standard.object(forKey: "mascotVisualStyle") != nil {
                initialStyle = MascotVisualStyle(rawValue: UserDefaults.standard.integer(forKey: "mascotVisualStyle")) ?? .pureInkLight
            } else {
                let isLight = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua
                initialStyle = isLight ? .pureInkDark : .pureInkLight
            }
            renderer = try MascotRenderer(view: canvas, matter: matter, shaderURL: shaderURL)
            renderer.style = initialStyle
            renderer.outlineMode = outlineMode
            renderer.setFontStyle(fontStyle)
            renderer.accentInk = .cyan
            renderer.glyphScaleMultiplier = glyphScale
            renderer.onSleepStateChanged = { [weak self] sleeping in
                DispatchQueue.main.async {
                    self?.sleepBadge.isHidden = !sleeping
                    self?.refreshStatusMenu()
                }
            }

            canvas.onPoke = { [weak self] in
                guard let self else { return }
                self.renderer.poke()
                self.soundEngine.playPoke()
                self.flashStatus("\(self.renderer.currentMotifLabel)")
            }
            canvas.onPet = { [weak self] _, _ in
                self?.renderer.triggerPet()
            }
            canvas.onDoubleClick = { [weak self] in
                self?.toggleInputPill()
            }
            canvas.onOrbitBegin = { [weak self] in
                self?.renderer?.beginManualOrbit()
            }
            canvas.onOrbit = { [weak self] dy, dx in
                self?.renderer?.applyManualOrbit(dy: dy, dx: dx)
            }
            canvas.onOrbitEnd = { [weak self] velY, velX in
                self?.renderer?.endManualOrbit(velY: velY, velX: velX)
            }
            canvas.onZoom = { [weak self] delta in
                guard let r = self?.renderer else { return }
                r.zoom = max(0.55, min(2.2, r.zoom * exp(delta)))
            }
            canvas.contextMenuProvider = { [weak self] in
                self?.buildMenu() ?? NSMenu()
            }

            panel.orderFrontRegardless()
            renderer.setHidden(false)
        } catch {
            fputs("Failed starting MascotRenderer: \(error)\n", stderr)
            NSApp.terminate(nil)
        }
    }

    private func setupWatcher() {
        let w = FileDeltaWatcher(fileURL: watchFileURL) { [weak self] delta in
            guard let self, self.watchEnabled else { return }
            self.ingestText(delta, sourceLabel: "scratchpad")
        }
        w.start()
        watcher = w

        sceneIdleTimer?.invalidate()
        sceneIdleTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkAmbientIdleFlush()
        }

        enterBridge.onSubmit = { [weak self] text, appName in
            guard let self, self.enterSyncEnabled else { return }
            self.ingestText(text, sourceLabel: appName)
        }
        enterBridge.onTrustChanged = { [weak self] trusted in
            guard let self else { return }
            self.enterSyncEnabled = trusted && self.enterBridge.isMonitoring
            if trusted {
                self.flashStatus("他アプリEnter連動 ON")
            }
            self.refreshStatusMenu()
        }
        if GlobalEnterBridge.isTrusted() {
            enterSyncEnabled = enterBridge.start()
        }
        refreshStatusMenu()
    }

    private func switchWatchFile(to url: URL) {
        watcher?.stop()
        watchFileURL = url
        UserDefaults.standard.set(url.path, forKey: "mascotWatchFilePath")
        sceneBuffer.reset()
        cooldownQueue.clear()
        let w = FileDeltaWatcher(fileURL: url) { [weak self] delta in
            guard let self, self.watchEnabled else { return }
            self.ingestText(delta, sourceLabel: "scratchpad")
        }
        w.start()
        watcher = w
        flashStatus("監視: \(url.lastPathComponent)")
        refreshStatusMenu()
    }

    private func recordTrail(_ title: String) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if sessionTrail.last != clean {
            sessionTrail.append(clean)
        }
        visitedMotifs.insert(clean)
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.title = "@"
        statusItem.button?.toolTip = "Glyph Matter Mascot"
        statusItem.menu = buildMenu()
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        // Primary writing companion controls
        let openWatchItem = NSMenuItem(title: "執筆ファイルを開く (\(watchFileURL.lastPathComponent))", action: #selector(openWatchFile), keyEquivalent: "")
        openWatchItem.target = self
        menu.addItem(openWatchItem)

        let displayPath = (watchFileURL.path as NSString).abbreviatingWithTildeInPath
        let watchPathItem = NSMenuItem(title: "監視先: \(displayPath)", action: nil, keyEquivalent: "")
        watchPathItem.isEnabled = false
        menu.addItem(watchPathItem)

        let chooseWatchItem = NSMenuItem(title: "監視する執筆ファイルを選ぶ…", action: #selector(chooseWatchFile), keyEquivalent: "")
        chooseWatchItem.target = self
        menu.addItem(chooseWatchItem)

        let watchItem = NSMenuItem(title: "執筆ファイル自動連動", action: #selector(toggleWatch), keyEquivalent: "")
        watchItem.target = self
        watchItem.state = watchEnabled ? .on : .off
        menu.addItem(watchItem)

        let trusted = GlobalEnterBridge.isTrusted()
        let enterTitle = trusted
            ? "他アプリのEnter連動"
            : "他アプリのEnter連動 (要アクセシビリティ許可)"
        let enterItem = NSMenuItem(title: enterTitle, action: #selector(toggleGlobalEnter), keyEquivalent: "")
        enterItem.target = self
        enterItem.state = (trusted && enterSyncEnabled) ? .on : .off
        menu.addItem(enterItem)

        if !trusted {
            let permItem = NSMenuItem(title: "アクセシビリティ設定を開く…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
            permItem.target = self
            menu.addItem(permItem)
        }

        let privacyItem = NSMenuItem(title: "原稿プライバシー保護（単語のみ送信）", action: #selector(togglePrivacyMode), keyEquivalent: "")
        privacyItem.target = self
        privacyItem.state = privacyKeywordsOnly ? .on : .off
        menu.addItem(privacyItem)

        menu.addItem(.separator())

        // Session trail & specimen card
        let trailRoot = NSMenuItem(title: "今日の変遷 (\(sessionTrail.count)件)", action: nil, keyEquivalent: "")
        let trailMenu = NSMenu()
        for (idx, title) in sessionTrail.enumerated() {
            let entryItem = NSMenuItem(title: "\(idx + 1). \(title)", action: nil, keyEquivalent: "")
            entryItem.isEnabled = false
            trailMenu.addItem(entryItem)
        }
        trailMenu.addItem(.separator())
        let saveTrailCardItem = NSMenuItem(title: "今日の標本カードを保存 (PNG)…", action: #selector(saveSpecimenCard), keyEquivalent: "s")
        saveTrailCardItem.target = self
        trailMenu.addItem(saveTrailCardItem)
        trailRoot.submenu = trailMenu
        menu.addItem(trailRoot)

        // Saved AI 3D sculptures grouped by motif (with multi-variant submenus)
        let groups = vertexClient.groupedLibrary
        var flatEntries: [SavedSculptureEntry] = []
        let savedRoot = NSMenuItem(title: "保存済みの造形図鑑 (\(vertexClient.savedCount)体)", action: nil, keyEquivalent: "")
        let savedMenu = NSMenu()
        if groups.isEmpty {
            let emptyItem = NSMenuItem(title: "まだありません（AI造形で自動保存）", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            savedMenu.addItem(emptyItem)
        } else {
            for group in groups {
                if group.entries.count == 1, let only = group.entries.first {
                    let tagIdx = flatEntries.count
                    flatEntries.append(only)
                    let item = NSMenuItem(title: only.blueprint.displayTitle, action: #selector(selectSavedSDF(_:)), keyEquivalent: "")
                    item.tag = tagIdx
                    item.target = self
                    item.state = (renderer?.isCustomMeshActive == true && renderer?.currentMotifLabel == only.blueprint.displayTitle) ? .on : .off
                    savedMenu.addItem(item)
                } else {
                    let groupRoot = NSMenuItem(title: "\(group.motif) (\(group.entries.count)種)", action: nil, keyEquivalent: "")
                    let sub = NSMenu()
                    for entry in group.entries {
                        let tagIdx = flatEntries.count
                        flatEntries.append(entry)
                        let vTitle = entry.variant.isEmpty ? "通常" : entry.variant
                        let item = NSMenuItem(title: vTitle, action: #selector(selectSavedSDF(_:)), keyEquivalent: "")
                        item.tag = tagIdx
                        item.target = self
                        item.state = (renderer?.isCustomMeshActive == true && renderer?.currentMotifLabel == entry.blueprint.displayTitle) ? .on : .off
                        sub.addItem(item)
                    }
                    groupRoot.submenu = sub
                    savedMenu.addItem(groupRoot)
                }
            }
        }
        savedMenuEntries = flatEntries
        savedRoot.submenu = savedMenu
        menu.addItem(savedRoot)

        if vertexClient.isConfigured {
            let regenItem = NSMenuItem(title: "今のモチーフで別の形を生成 (別バリエーション)", action: #selector(regenerateVariant), keyEquivalent: "r")
            regenItem.target = self
            menu.addItem(regenItem)
        }

        menu.addItem(.separator())

        // Visual style submenu
        let styleRoot = NSMenuItem(title: "見た目スタイル", action: nil, keyEquivalent: "")
        let styleMenu = NSMenu()
        for s in MascotVisualStyle.allCases {
            let item = NSMenuItem(title: s.label, action: #selector(selectStyle(_:)), keyEquivalent: "")
            item.tag = s.rawValue
            item.target = self
            item.state = (renderer?.style == s) ? .on : .off
            styleMenu.addItem(item)
        }
        styleRoot.submenu = styleMenu
        menu.addItem(styleRoot)

        let outlineRoot = NSMenuItem(title: "輪郭・背景分離", action: nil, keyEquivalent: "")
        let outlineMenu = NSMenu()
        for mode in MascotOutlineMode.allCases {
            let item = NSMenuItem(title: mode.label, action: #selector(selectOutlineMode(_:)), keyEquivalent: "")
            item.tag = mode.rawValue
            item.target = self
            item.state = (outlineMode == mode) ? .on : .off
            outlineMenu.addItem(item)
        }
        outlineRoot.submenu = outlineMenu
        menu.addItem(outlineRoot)

        // Font submenu
        let fontRoot = NSMenuItem(title: "フォント", action: nil, keyEquivalent: "")
        let fontMenu = NSMenu()
        for (index, fontStyle) in MascotFontStyle.allCases.enumerated() {
            let item = NSMenuItem(title: fontStyle.label, action: #selector(selectFontStyle(_:)), keyEquivalent: "")
            item.tag = index
            item.target = self
            item.state = (renderer?.fontStyle == fontStyle) ? .on : .off
            fontMenu.addItem(item)
        }
        fontRoot.submenu = fontMenu
        menu.addItem(fontRoot)

        // Size submenu + stepless HUD
        let sizeRoot = NSMenuItem(title: "サイズ (\(Int(currentSize))px)", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        let hudItem = NSMenuItem(title: "スライダーで無段階調整…", action: #selector(openSizeHUD), keyEquivalent: "")
        hudItem.target = self
        sizeMenu.addItem(hudItem)
        sizeMenu.addItem(.separator())
        for (label, size) in [("小 (340)", 340), ("中 (460)", 460), ("大 (600)", 600)] {
            let item = NSMenuItem(title: label, action: #selector(selectSize(_:)), keyEquivalent: "")
            item.tag = size
            item.target = self
            item.state = abs(Int(currentSize) - size) < 12 ? .on : .off
            sizeMenu.addItem(item)
        }
        sizeRoot.submenu = sizeMenu
        menu.addItem(sizeRoot)

        menu.addItem(.separator())

        let feedItem = NSMenuItem(title: "手動テスト入力（デバッグ用）…", action: #selector(openInputPill), keyEquivalent: "")
        feedItem.target = self
        menu.addItem(feedItem)

        // Shapes submenu
        let shapeRoot = NSMenuItem(title: "形を選ぶ (\(renderer?.currentMotifLabel ?? "クラゲ"))", action: nil, keyEquivalent: "")
        let shapeMenu = NSMenu()
        for shape in MetalShape.allCases {
            let item = NSMenuItem(title: shape.label, action: #selector(selectShape(_:)), keyEquivalent: "")
            item.tag = shape.rawValue
            item.target = self
            item.state = (renderer?.isCustomMeshActive != true && renderer?.matter.state.shape == shape) ? .on : .off
            shapeMenu.addItem(item)
        }
        shapeRoot.submenu = shapeMenu
        menu.addItem(shapeRoot)

        // Built-in local 3D SDF showcase models
        let sdfRoot = NSMenuItem(title: "サンプル3D造形を試す (ローカルSDF)", action: nil, keyEquivalent: "")
        let sdfMenu = NSMenu()
        for (idx, bp) in ProceduralSDFModeler.builtinBlueprints.enumerated() {
            let item = NSMenuItem(title: bp.motif, action: #selector(selectBuiltinSDF(_:)), keyEquivalent: "")
            item.tag = idx
            item.target = self
            item.state = (renderer?.isCustomMeshActive == true && renderer?.currentMotifLabel == bp.motif) ? .on : .off
            sdfMenu.addItem(item)
        }
        sdfRoot.submenu = sdfMenu
        menu.addItem(sdfRoot)

        let vertexToggle = NSMenuItem(title: "AI 3Dモデリング (Vertex AI)", action: #selector(toggleVertexModeling), keyEquivalent: "")
        vertexToggle.target = self
        vertexToggle.state = (vertexClient.isEnabled && vertexClient.isConfigured) ? .on : .off
        menu.addItem(vertexToggle)

        let vertexConfigTitle = vertexClient.isConfigured
            ? "Vertex AI 設定 (設定済み・\(vertexClient.storedModel))…"
            : "Vertex AI 設定 (APIキー未設定)…"
        let vertexConfigItem = NSMenuItem(title: vertexConfigTitle, action: #selector(configureVertexAI), keyEquivalent: "")
        vertexConfigItem.target = self
        menu.addItem(vertexConfigItem)

        let ctItem = NSMenuItem(title: "クリック透過 (背景操作優先)", action: #selector(toggleClickThrough), keyEquivalent: "")
        ctItem.target = self
        ctItem.state = clickThrough ? .on : .off
        menu.addItem(ctItem)

        let soundItem = NSMenuItem(title: "ASMR サウンド", action: #selector(toggleSound), keyEquivalent: "")
        soundItem.target = self
        soundItem.state = soundEngine.enabled ? .on : .off
        menu.addItem(soundItem)

        let sleepTitle = (renderer?.isSleeping == true) ? "起こす" : "うたた寝させる"
        let sleepItem = NSMenuItem(title: sleepTitle, action: #selector(toggleSleep), keyEquivalent: "")
        sleepItem.target = self
        menu.addItem(sleepItem)

        let pauseTitle = (renderer?.paused == true) ? "動かす" : "止める"
        let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(togglePause), keyEquivalent: "")
        pauseItem.target = self
        menu.addItem(pauseItem)

        let visTitle = (panel?.isVisible == true) ? "隠す" : "表示する"
        let visItem = NSMenuItem(title: visTitle, action: #selector(toggleVisible), keyEquivalent: "")
        visItem.target = self
        menu.addItem(visItem)

        let resetItem = NSMenuItem(title: "リセット (@へ戻す)", action: #selector(resetToSeed), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)

        menu.addItem(.separator())
        let hintItem = NSMenuItem(title: "操作: ドラッグで360°回転 / ⌥ドラッグで移動 / スクロールで拡大縮小", action: nil, keyEquivalent: "")
        hintItem.isEnabled = false
        menu.addItem(hintItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "終了", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    private func refreshStatusMenu() {
        statusItem.menu = buildMenu()
    }

    private func flashStatus(_ text: String) {
        statusBadge.stringValue = "  \(text)  "
        statusBadge.isHidden = false
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(hideStatusBadge), object: nil)
        perform(#selector(hideStatusBadge), with: nil, afterDelay: 2.0)
    }

    @objc private func hideStatusBadge() {
        statusBadge.isHidden = true
    }

    @objc private func openInputPill() {
        if !panel.isVisible {
            panel.orderFrontRegardless()
            renderer.setHidden(false)
        }
        if clickThrough {
            clickThrough = false
            panel.ignoresMouseEvents = false
        }
        inputPill.isHidden = false
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(inputField)
        refreshStatusMenu()
    }

    private func toggleInputPill() {
        if inputPill.isHidden {
            openInputPill()
        } else {
            inputPill.isHidden = true
            panel.makeFirstResponder(canvas)
        }
    }

    @objc private func submitInput() {
        let text = inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            inputPill.isHidden = true
            return
        }
        ingestText(text, sourceLabel: "input")
        inputField.stringValue = ""
        inputPill.isHidden = true
        panel.makeFirstResponder(canvas)
    }

    private func ingestText(_ text: String, sourceLabel: String) {
        let isManual = (sourceLabel == "input")
        let charCount = max(1, MetalMatter.split(text).count)
        let repeats = max(1, min(64, Int(ceil(260.0 / Double(charCount)))))
        let previousShape = renderer.matter.state.shape
        let wasCustom = renderer.isCustomMeshActive

        if isManual {
            let assoc = association.ingest(text, now: renderer.matter.state.time)
            let explicitShape = MetalShape.inText(text)
            let ink = MetalInk.inText(text) ?? assoc.ink
            let res = renderer.matter.add(text, repeatCount: repeats, ink: ink)

            let offlineSDF = (explicitShape == nil) ? ProceduralSDFModeler.matchBuiltinBlueprint(for: text) : nil
            let willUseRemoteAI = vertexClient.isEnabled && vertexClient.isConfigured && explicitShape == nil

            if let explicitShape {
                association.setManualShape(explicitShape, now: renderer.matter.state.time)
                renderer.accentInk = ink
                renderer.changeShape(explicitShape, morphDuration: MascotRenderer.manualMorphDuration)
                recordTrail(explicitShape.label)
            } else if !willUseRemoteAI, let offlineSDF {
                sculptBlueprintInBackground(offlineSDF, statusTag: "造形", morphDuration: MascotRenderer.manualMorphDuration)
            } else if assoc.switched && !willUseRemoteAI {
                renderer.accentInk = assoc.ink
                renderer.changeShape(assoc.shape, morphDuration: MascotRenderer.manualMorphDuration)
                recordTrail(assoc.shape.label)
            }

            let didTransform = (!wasCustom && renderer.matter.state.shape != previousShape) || (wasCustom && !renderer.isCustomMeshActive)
            visitedShapes.insert(renderer.matter.state.shape)
            eatenTodayCount += res.added
            try? renderer.rebuild()
            renderer.triggerFeed()
            if didTransform {
                soundEngine.playTransform()
            } else if res.added > 0 {
                soundEngine.playEat(charCount: charCount)
            }
            if res.added > 0 {
                flashStatus("追加: \(renderer.currentMotifLabel)")
            }
            refreshStatusMenu()

            if willUseRemoteAI {
                lastSculptPromptText = text
                vertexClient.requestBlueprint(
                    for: text,
                    bypassCooldown: true,
                    forceNewVariant: false,
                    mode: .manualTest,
                    privacyKeywordsOnly: false,
                    currentMotif: renderer.currentMotifLabel,
                    onRemoteStart: { [weak self] in
                        DispatchQueue.main.async { self?.flashStatus("モデリング中…") }
                    },
                    completion: { [weak self] result in
                        guard let self else { return }
                        switch result {
                        case .success(let blueprint):
                            if let blueprint {
                                self.sculptBlueprintInBackground(blueprint, statusTag: "造形", morphDuration: MascotRenderer.manualMorphDuration)
                            }
                        case .failure(let err):
                            let isTimeout = (err as? URLError)?.code == .timedOut
                                || err.localizedDescription.lowercased().contains("timed out")
                            let errLabel = isTimeout ? "AIタイムアウト" : "AI失敗"
                            if let offlineSDF {
                                DispatchQueue.main.async {
                                    self.flashStatus("\(errLabel)→ローカル造形")
                                }
                                self.sculptBlueprintInBackground(offlineSDF, statusTag: "\(errLabel)→ローカル", morphDuration: MascotRenderer.manualMorphDuration)
                            } else {
                                DispatchQueue.main.async {
                                    self.flashStatus("AI造形失敗: \(err.localizedDescription)")
                                }
                            }
                        }
                    }
                )
            }
            return
        }

        // Ambient writing companion path: eat prose quietly, morph slowly on scene boundary / pause
        let ink = MetalInk.inText(text) ?? renderer.accentInk
        let res = renderer.matter.add(text, repeatCount: repeats, ink: ink)
        eatenTodayCount += res.added
        try? renderer.rebuild()
        renderer.triggerFeed()
        if res.added > 0 {
            soundEngine.playEat(charCount: charCount)
        }
        if SceneWritingBuffer.containsSceneBreak(text) {
            cooldownQueue.clear()
        }
        if let flushedScene = sceneBuffer.append(text, now: Date().timeIntervalSinceReferenceDate) {
            distillAmbientScene(flushedScene)
        }
    }

    private func checkAmbientIdleFlush() {
        guard watchEnabled || enterSyncEnabled else { return }
        if vertexClient.isEnabled && vertexClient.isConfigured,
           let deferred = cooldownQueue.dequeueIfReady(
               cooldownRemaining: vertexClient.remainingAutoCooldown(),
               isInFlight: isAmbientRequestInFlight
           ) {
            distillAmbientScene(deferred)
            return
        }
        if let scene = sceneBuffer.checkIdleFlush(now: Date().timeIntervalSinceReferenceDate) {
            distillAmbientScene(scene)
        }
    }

    private func distillAmbientScene(_ sceneText: String) {
        if vertexClient.isEnabled && vertexClient.isConfigured {
            if isAmbientRequestInFlight {
                cooldownQueue.enqueue(sceneText)
                AmbientDiagnosticLogger.log(event: "scene_deferred_inflight", fields: [
                    "charCount": sceneText.count,
                    "currentMotif": renderer.currentMotifLabel
                ])
                return
            }
            let remaining = vertexClient.remainingAutoCooldown()
            if remaining > 0 {
                cooldownQueue.enqueue(sceneText)
                AmbientDiagnosticLogger.log(event: "scene_deferred_cooldown", fields: [
                    "remainingSec": Int(ceil(remaining)),
                    "charCount": sceneText.count,
                    "currentMotif": renderer.currentMotifLabel
                ])
                return
            }
        }
        lastSculptPromptText = sceneText
        AmbientDiagnosticLogger.log(event: "scene_flushed", fields: [
            "charCount": sceneText.count,
            "currentMotif": renderer.currentMotifLabel,
            "privacyKeywordsOnly": privacyKeywordsOnly
        ])
        if vertexClient.isEnabled && vertexClient.isConfigured {
            isAmbientRequestInFlight = true
            vertexClient.requestBlueprint(
                for: sceneText,
                bypassCooldown: false,
                forceNewVariant: false,
                mode: .ambientScene,
                privacyKeywordsOnly: privacyKeywordsOnly,
                currentMotif: renderer.currentMotifLabel,
                onRemoteStart: nil,
                completion: { [weak self] result in
                    guard let self else { return }
                    if case .success(let blueprint) = result, let blueprint {
                        self.sculptBlueprintInBackground(
                            blueprint,
                            statusTag: nil,
                            morphDuration: MascotRenderer.ambientMorphDuration,
                            onFinished: { [weak self] in
                                self?.isAmbientRequestInFlight = false
                            }
                        )
                    } else {
                        DispatchQueue.main.async { [weak self] in
                            self?.isAmbientRequestInFlight = false
                        }
                    }
                }
            )
        } else {
            let assoc = association.ingest(sceneText, now: renderer.matter.state.time)
            if assoc.switched {
                renderer.accentInk = assoc.ink
                renderer.changeShape(assoc.shape, morphDuration: MascotRenderer.ambientMorphDuration)
                visitedShapes.insert(assoc.shape)
                recordTrail(assoc.shape.label)
                refreshStatusMenu()
            }
        }
    }

    private func sculptBlueprintInBackground(
        _ blueprint: SDFBlueprint,
        statusTag: String?,
        morphDuration: Float = MascotRenderer.manualMorphDuration,
        onFinished: (() -> Void)? = nil
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let model = ProceduralSDFModeler.buildModel(from: blueprint)
            DispatchQueue.main.async {
                guard let self else {
                    onFinished?()
                    return
                }
                if let model {
                    self.renderer.applyCustomModel(model, morphDuration: morphDuration)
                    self.recordTrail(model.displayTitle)
                    if let statusTag {
                        self.soundEngine.playTransform()
                        self.flashStatus("\(statusTag): \(model.displayTitle)")
                    }
                    self.refreshStatusMenu()
                }
                onFinished?()
            }
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            inputPill.isHidden = true
            panel.makeFirstResponder(canvas)
            return true
        }
        return false
    }

    @objc private func selectShape(_ sender: NSMenuItem) {
        guard let shape = MetalShape(rawValue: sender.tag) else { return }
        association.setManualShape(shape, now: renderer.matter.state.time)
        renderer.changeShape(shape, morphDuration: MascotRenderer.manualMorphDuration)
        visitedShapes.insert(shape)
        recordTrail(shape.label)
        renderer.poke()
        soundEngine.playTransform()
        flashStatus(shape.label)
        refreshStatusMenu()
    }

    @objc private func selectBuiltinSDF(_ sender: NSMenuItem) {
        let all = ProceduralSDFModeler.builtinBlueprints
        guard sender.tag >= 0, sender.tag < all.count else { return }
        flashStatus("造形中…")
        sculptBlueprintInBackground(all[sender.tag], statusTag: "サンプル造形", morphDuration: MascotRenderer.manualMorphDuration)
    }

    @objc private func selectSavedSDF(_ sender: NSMenuItem) {
        guard sender.tag >= 0, sender.tag < savedMenuEntries.count else { return }
        let entry = savedMenuEntries[sender.tag]
        lastSculptPromptText = entry.motif
        flashStatus("造形中…")
        sculptBlueprintInBackground(entry.blueprint, statusTag: "図鑑", morphDuration: MascotRenderer.manualMorphDuration)
    }

    @objc private func regenerateVariant() {
        let basePrompt: String
        if !lastSculptPromptText.isEmpty {
            basePrompt = lastSculptPromptText
        } else if renderer.isCustomMeshActive, let motif = renderer.customModel?.motif {
            basePrompt = motif
        } else {
            basePrompt = renderer.matter.state.shape.label
        }
        vertexClient.requestBlueprint(
            for: basePrompt,
            bypassCooldown: true,
            forceNewVariant: true,
            mode: .manualTest,
            privacyKeywordsOnly: false,
            currentMotif: renderer.currentMotifLabel,
            onRemoteStart: { [weak self] in
                DispatchQueue.main.async { self?.flashStatus("別造形を生成中…") }
            },
            completion: { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let blueprint):
                    if let blueprint {
                        self.sculptBlueprintInBackground(blueprint, statusTag: "別造形", morphDuration: MascotRenderer.manualMorphDuration)
                    }
                case .failure(let err):
                    DispatchQueue.main.async {
                        self.flashStatus("AI造形エラー: \(err.localizedDescription)")
                    }
                }
            }
        )
    }

    @objc private func toggleVertexModeling() {
        if !vertexClient.isConfigured {
            configureVertexAI()
            return
        }
        vertexClient.isEnabled.toggle()
        flashStatus(vertexClient.isEnabled ? "AI 3Dモデリング ON" : "AI 3Dモデリング OFF")
        refreshStatusMenu()
    }

    @objc private func configureVertexAI() {
        let alert = NSAlert()
        alert.messageText = "Vertex AI 3Dモデリング設定"
        alert.informativeText = "Google Cloud Console で作成した Gemini 用 API キーを入力してください。\nキーはこの Mac 内の外部領域（0600権限）にのみ保存され、Git リポジトリには一切保存されません。"
        alert.addButton(withTitle: "保存して有効化")
        alert.addButton(withTitle: "キャンセル")

        let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: 360, height: 96))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8

        let keyField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        keyField.placeholderString = vertexClient.isConfigured ? "APIキー（変更する場合のみ入力）" : "APIキーを貼り付け…"

        let projectField = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        projectField.placeholderString = "GCP プロジェクトID（gemini-4-hydrogen 利用時に必須）"
        projectField.stringValue = vertexClient.effectiveProjectId

        let modelRow = NSStackView()
        modelRow.orientation = .horizontal
        modelRow.spacing = 8
        let modelLabel = NSTextField(labelWithString: "モデル:")
        let modelPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 24), pullsDown: false)
        let choices = VertexModelerClient.supportedModels
        modelPopup.addItems(withTitles: choices)
        if let idx = choices.firstIndex(of: vertexClient.storedModel) {
            modelPopup.selectItem(at: idx)
        }
        modelRow.addArrangedSubview(modelLabel)
        modelRow.addArrangedSubview(modelPopup)

        stack.addArrangedSubview(keyField)
        stack.addArrangedSubview(projectField)
        stack.addArrangedSubview(modelRow)
        alert.accessoryView = stack

        NSApp.activate(ignoringOtherApps: true)
        let resp = alert.runModal()
        guard resp == .alertFirstButtonReturn else { return }

        let entered = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let enteredProj = projectField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenModel = modelPopup.titleOfSelectedItem ?? VertexModelerClient.defaultModel
        vertexClient.saveConfig(apiKey: entered.isEmpty ? nil : entered, projectId: enteredProj, model: chosenModel, enabled: true)
        if vertexClient.isConfigured {
            soundEngine.playTransform()
            flashStatus("Vertex AI 有効化 (\(chosenModel))")
        } else {
            flashStatus("APIキーが空です")
        }
        refreshStatusMenu()
    }

    @objc private func selectStyle(_ sender: NSMenuItem) {
        guard let s = MascotVisualStyle(rawValue: sender.tag) else { return }
        UserDefaults.standard.set(s.rawValue, forKey: "mascotVisualStyle")
        renderer.setStyle(s)
        soundEngine.playPoke()
        flashStatus(s.label)
        refreshStatusMenu()
    }

    @objc private func selectOutlineMode(_ sender: NSMenuItem) {
        guard let mode = MascotOutlineMode(rawValue: sender.tag) else { return }
        outlineMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "mascotOutlineMode")
        renderer.setOutlineMode(mode)
        soundEngine.playPoke()
        flashStatus(mode.label)
        refreshStatusMenu()
    }

    @objc private func selectFontStyle(_ sender: NSMenuItem) {
        let all = MascotFontStyle.allCases
        guard sender.tag >= 0, sender.tag < all.count else { return }
        let style = all[sender.tag]
        fontStyle = style
        UserDefaults.standard.set(sender.tag, forKey: "mascotFontStyle")
        renderer.setFontStyle(style)
        soundEngine.playPoke()
        flashStatus(style.label)
        refreshStatusMenu()
    }

    @objc private func toggleSound() {
        soundEngine.enabled.toggle()
        if soundEngine.enabled { soundEngine.playPoke() }
        flashStatus(soundEngine.enabled ? "サウンド ON" : "サウンド OFF")
        refreshStatusMenu()
    }

    @objc private func toggleSleep() {
        if renderer.isSleeping {
            renderer.wakeUp()
            soundEngine.playPoke()
            flashStatus("お目覚め")
        } else {
            renderer.forceSleep()
            flashStatus("うたた寝")
        }
        refreshStatusMenu()
    }

    @objc private func saveSpecimenCard() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmm"
        panel.nameFieldStringValue = "glyph-specimen-\(renderer.currentMotifEnglish)-\(fmt.string(from: Date())).png"
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] result in
            guard let self, result == .OK, let url = panel.url else { return }
            do {
                try self.renderer.exportSpecimenCard(
                    to: url,
                    eatenToday: self.eatenTodayCount,
                    visitedShapes: Array(self.visitedShapes),
                    motifTrail: self.sessionTrail
                )
                self.soundEngine.playTransform()
                self.flashStatus("標本カード保存完了")
            } catch {
                self.flashStatus("保存失敗: \(error.localizedDescription)")
            }
        }
    }

    private func applyPanelSize(_ nextSize: CGFloat) {
        let clamped = CGFloat(min(680, max(220, nextSize.rounded())))
        currentSize = clamped
        UserDefaults.standard.set(Double(clamped), forKey: "mascotWindowSize")
        var f = panel.frame
        let centerX = f.midX
        let minY = f.minY
        f = NSRect(x: centerX - clamped / 2, y: minY, width: clamped, height: clamped)
        panel.setFrame(f, display: true)
        renderer.resize()
        windowSizeSlider?.doubleValue = Double(clamped)
        windowSizeLabel?.stringValue = "\(Int(clamped)) px"
    }

    @objc private func selectSize(_ sender: NSMenuItem) {
        applyPanelSize(CGFloat(sender.tag))
        refreshStatusMenu()
    }

    @objc private func openSizeHUD() {
        if let sp = sizePanel {
            sp.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let sp = NSPanel(
            contentRect: NSRect(x: panel.frame.minX, y: max(40, panel.frame.minY - 126), width: 290, height: 118),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        sp.title = "サイズ無段階調整"
        sp.level = .floating
        sp.isReleasedWhenClosed = false

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 290, height: 118))

        let wTitle = NSTextField(labelWithString: "ウィンドウ:")
        wTitle.font = .systemFont(ofSize: 12)
        wTitle.frame = NSRect(x: 14, y: 76, width: 76, height: 18)

        let wVal = NSTextField(labelWithString: "\(Int(currentSize)) px")
        wVal.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        wVal.alignment = .right
        wVal.frame = NSRect(x: 222, y: 76, width: 54, height: 18)

        let wSlider = NSSlider(value: Double(currentSize), minValue: 220, maxValue: 680, target: self, action: #selector(windowSizeSliderChanged(_:)))
        wSlider.isContinuous = true
        wSlider.frame = NSRect(x: 92, y: 74, width: 126, height: 22)

        let gTitle = NSTextField(labelWithString: "文字サイズ:")
        gTitle.font = .systemFont(ofSize: 12)
        gTitle.frame = NSRect(x: 14, y: 34, width: 76, height: 18)

        let gVal = NSTextField(labelWithString: "\(Int((glyphScale * 100).rounded()))%")
        gVal.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        gVal.alignment = .right
        gVal.frame = NSRect(x: 222, y: 34, width: 54, height: 18)

        let gSlider = NSSlider(value: Double(glyphScale), minValue: 0.65, maxValue: 1.50, target: self, action: #selector(glyphScaleSliderChanged(_:)))
        gSlider.isContinuous = true
        gSlider.frame = NSRect(x: 92, y: 32, width: 126, height: 22)

        root.addSubview(wTitle)
        root.addSubview(wSlider)
        root.addSubview(wVal)
        root.addSubview(gTitle)
        root.addSubview(gSlider)
        sp.contentView = root

        windowSizeSlider = wSlider
        windowSizeLabel = wVal
        glyphScaleSlider = gSlider
        glyphScaleLabel = gVal
        sizePanel = sp

        NSApp.activate(ignoringOtherApps: true)
        sp.makeKeyAndOrderFront(nil)
    }

    @objc private func windowSizeSliderChanged(_ sender: NSSlider) {
        applyPanelSize(CGFloat(sender.doubleValue))
        refreshStatusMenu()
    }

    @objc private func glyphScaleSliderChanged(_ sender: NSSlider) {
        let next = Float(min(1.50, max(0.65, sender.doubleValue)))
        glyphScale = next
        UserDefaults.standard.set(Double(next), forKey: "mascotGlyphScale")
        renderer.glyphScaleMultiplier = next
        glyphScaleLabel?.stringValue = "\(Int((next * 100).rounded()))%"
        if renderer.paused && !renderer.hidden { canvas.draw() }
    }

    @objc private func toggleClickThrough() {
        clickThrough.toggle()
        panel.ignoresMouseEvents = clickThrough
        flashStatus(clickThrough ? "クリック透過 ON" : "クリック透過 OFF")
        refreshStatusMenu()
    }

    @objc private func openWatchFile() {
        NSWorkspace.shared.open(watchFileURL)
    }

    @objc private func chooseWatchFile() {
        let openPanel = NSOpenPanel()
        openPanel.title = "監視する執筆ファイルを選択"
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = false
        openPanel.allowedContentTypes = [.plainText, UTType(filenameExtension: "md") ?? .plainText]
        openPanel.directoryURL = watchFileURL.deletingLastPathComponent()
        NSApp.activate(ignoringOtherApps: true)
        if openPanel.runModal() == .OK, let url = openPanel.url {
            switchWatchFile(to: url)
        }
    }

    @objc private func togglePrivacyMode() {
        privacyKeywordsOnly.toggle()
        UserDefaults.standard.set(privacyKeywordsOnly, forKey: "mascotPrivacyKeywordsOnly")
        flashStatus(privacyKeywordsOnly ? "原稿プライバシー保護 ON（単語のみ送信）" : "原稿プライバシー保護 OFF（場面文送信）")
        refreshStatusMenu()
    }

    @objc private func toggleWatch() {
        watchEnabled.toggle()
        flashStatus(watchEnabled ? "執筆ファイル自動連動 ON" : "執筆ファイル自動連動 OFF")
        refreshStatusMenu()
    }

    @objc private func toggleGlobalEnter() {
        if !GlobalEnterBridge.isTrusted() {
            enterSyncEnabled = false
            _ = enterBridge.start()
            GlobalEnterBridge.requestPermissionAndOpenSettings()
            flashStatus("アクセシビリティ許可待ち…")
            refreshStatusMenu()
            return
        }
        if enterSyncEnabled {
            enterSyncEnabled = false
            enterBridge.stop()
            flashStatus("Enter連動 OFF")
        } else {
            enterSyncEnabled = enterBridge.start()
            flashStatus(enterSyncEnabled ? "Enter連動 ON" : "開始失敗")
        }
        refreshStatusMenu()
    }

    @objc private func openAccessibilitySettings() {
        GlobalEnterBridge.requestPermissionAndOpenSettings()
        flashStatus("アクセシビリティ設定を開きました")
    }

    @objc private func togglePause() {
        renderer.setPaused(!renderer.paused)
        refreshStatusMenu()
    }

    @objc private func toggleVisible() {
        if panel.isVisible {
            renderer.setHidden(true)
            panel.orderOut(nil)
        } else {
            panel.orderFrontRegardless()
            renderer.setHidden(false)
        }
        refreshStatusMenu()
    }

    @objc private func resetToSeed() {
        sceneBuffer.reset()
        cooldownQueue.clear()
        sessionTrail = ["クラゲ"]
        visitedShapes = [.jellyfish]
        visitedMotifs = ["クラゲ"]
        renderer.matter = MetalMatter()
        try? renderer.rebuild()
        renderer.changeShape(.jellyfish, morphDuration: MascotRenderer.manualMorphDuration)
        flashStatus("@ リセット")
        refreshStatusMenu()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

let delegate = MascotAppDelegate(arguments: CommandLine.arguments)
let app = NSApplication.shared
app.delegate = delegate
app.run()
