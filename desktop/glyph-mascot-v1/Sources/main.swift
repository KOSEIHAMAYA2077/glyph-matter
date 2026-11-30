import AppKit
import MetalKit

final class MascotPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class MascotCanvas: MTKView {
    var onPoke: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onOrbit: ((Float, Float) -> Void)?
    var onZoom: ((Float) -> Void)?
    var contextMenuProvider: (() -> NSMenu)?

    private var dragStartScreen: NSPoint = .zero
    private var windowStartOrigin: NSPoint = .zero
    private var totalDragDistance: CGFloat = 0
    private var isOrbiting = false

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        dragStartScreen = NSEvent.mouseLocation
        windowStartOrigin = window?.frame.origin ?? .zero
        totalDragDistance = 0
        isOrbiting = event.modifierFlags.contains(.option)
    }

    override func mouseDragged(with event: NSEvent) {
        let now = NSEvent.mouseLocation
        let dx = now.x - dragStartScreen.x
        let dy = now.y - dragStartScreen.y
        totalDragDistance = max(totalDragDistance, hypot(dx, dy))

        if isOrbiting || event.modifierFlags.contains(.option) {
            onOrbit?(Float(event.deltaX) * 0.008, Float(event.deltaY) * 0.008)
        } else if let win = window {
            win.setFrameOrigin(NSPoint(x: windowStartOrigin.x + dx, y: windowStartOrigin.y + dy))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if totalDragDistance < 4 {
            if event.clickCount >= 2 {
                onDoubleClick?()
            } else {
                onPoke?()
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
    var statusItem: NSStatusItem!
    var renderer: MascotRenderer!
    var association = AmbientAssociationEngine(initialShape: .jellyfish, initialInk: .cyan)
    var watcher: FileDeltaWatcher?
    var enterBridge = GlobalEnterBridge()
    var enterSyncEnabled = false
    var watchEnabled = true
    var clickThrough = false
    var currentSize: CGFloat = 340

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
        // Walk up from executable/bundle or working directory to find repo root / scratchpad.md
        var candidates: [URL] = [
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
            Bundle.main.bundleURL.deletingLastPathComponent(),
        ]
        if let exe = Bundle.main.executableURL {
            candidates.append(exe.deletingLastPathComponent())
        }
        let fm = FileManager.default
        for start in candidates {
            var cur = start
            for _ in 0..<6 {
                let scratch = cur.appendingPathComponent("scratchpad.md")
                let gitDir = cur.appendingPathComponent(".git")
                if fm.fileExists(atPath: scratch.path) || fm.fileExists(atPath: gitDir.path) {
                    return scratch
                }
                let parent = cur.deletingLastPathComponent()
                if parent.path == cur.path { break }
                cur = parent
            }
        }
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("org.glyphmatter.mascot.v1", isDirectory: true)
        return appSupport.appendingPathComponent("scratchpad.md")
    }

    private static func seedInitialMatter() -> MetalMatter {
        var matter = MetalMatter()
        let seedText = "深い海の底で透明なクラゲがゆらゆらと漂い、言葉の気配が静かな輪郭を結んでいく"
        _ = matter.add(seedText, repeatCount: 10, ink: .cyan)
        matter.state.shape = .jellyfish
        matter.state.time = 12.0
        return matter
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let outDir = argument("--verify-png") {
            runHeadlessVerification(outputDir: URL(fileURLWithPath: outDir, isDirectory: true))
            return
        }

        NSApp.setActivationPolicy(.accessory)
        setupMenuBar()
        setupFloatingPanel()
        setupWatcher()
    }

    private func runHeadlessVerification(outputDir: URL) {
        do {
            guard let shaderURL = Bundle.main.url(forResource: "MascotGlyphs", withExtension: "metal")
                ?? findLocalShaderURL() else {
                throw MetalLabError.missingShader
            }
            let matter = Self.seedInitialMatter()
            let r = try MascotRenderer(view: nil, matter: matter, shaderURL: shaderURL)
            r.style = .smokeAccent
            r.accentInk = .cyan
            try r.renderOffscreenPNG(to: outputDir.appendingPathComponent("jellyfish-transparent.png"), backdropRGB: nil)
            try r.renderOffscreenPNG(to: outputDir.appendingPathComponent("jellyfish-on-light.png"), backdropRGB: (0.95, 0.96, 0.98))

            r.changeShape(.bird)
            r.switchedAt = -100
            r.style = .designAhWhiteRim
            r.turnY = -0.35
            try r.renderOffscreenPNG(to: outputDir.appendingPathComponent("bird-on-dark.png"), backdropRGB: (0.09, 0.11, 0.15))

            r.changeShape(.butterfly)
            r.switchedAt = -100
            r.style = .smokeAccent
            r.accentInk = .pink
            r.turnX = 0.25
            try r.renderOffscreenPNG(to: outputDir.appendingPathComponent("butterfly-on-light.png"), backdropRGB: (0.94, 0.94, 0.96))
            print("Exported 4 GPU verification PNGs to \(outputDir.path)")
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
        ])

        do {
            guard let shaderURL = Bundle.main.url(forResource: "MascotGlyphs", withExtension: "metal")
                ?? findLocalShaderURL() else {
                throw MetalLabError.missingShader
            }
            let matter = Self.seedInitialMatter()
            renderer = try MascotRenderer(view: canvas, matter: matter, shaderURL: shaderURL)
            renderer.style = .smokeAccent
            renderer.accentInk = .cyan

            canvas.onPoke = { [weak self] in
                self?.renderer.poke()
                self?.flashStatus("\(self?.renderer.matter.state.shape.label ?? "")")
            }
            canvas.onDoubleClick = { [weak self] in
                self?.toggleInputPill()
            }
            canvas.onOrbit = { [weak self] dy, dx in
                guard let r = self?.renderer else { return }
                r.turnY += dy
                r.turnX = max(-1.4, min(1.4, r.turnX + dx))
            }
            canvas.onZoom = { [weak self] delta in
                guard let r = self?.renderer else { return }
                r.zoom = max(0.65, min(2.2, r.zoom * exp(delta)))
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
        let watchURL = argument("--watch-file").map { URL(fileURLWithPath: $0) } ?? Self.defaultWatchFileURL()
        let w = FileDeltaWatcher(fileURL: watchURL) { [weak self] delta in
            guard let self, self.watchEnabled else { return }
            self.ingestText(delta, sourceLabel: "scratchpad")
        }
        w.start()
        watcher = w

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
            refreshStatusMenu()
        }
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.title = "@"
        statusItem.button?.toolTip = "Glyph Matter Mascot"
        statusItem.menu = buildMenu()
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        let feedItem = NSMenuItem(title: "言葉を食べさせる…", action: #selector(openInputPill), keyEquivalent: "")
        feedItem.target = self
        menu.addItem(feedItem)
        menu.addItem(.separator())

        // Shapes submenu
        let shapeRoot = NSMenuItem(title: "形を選ぶ (\(renderer?.matter.state.shape.label ?? "クラゲ"))", action: nil, keyEquivalent: "")
        let shapeMenu = NSMenu()
        for shape in MetalShape.allCases {
            let item = NSMenuItem(title: shape.label, action: #selector(selectShape(_:)), keyEquivalent: "")
            item.tag = shape.rawValue
            item.target = self
            item.state = (renderer?.matter.state.shape == shape) ? .on : .off
            shapeMenu.addItem(item)
        }
        shapeRoot.submenu = shapeMenu
        menu.addItem(shapeRoot)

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

        // Size submenu
        let sizeRoot = NSMenuItem(title: "ウィンドウサイズ", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        for (label, size) in [("小 (260)", 260), ("中 (340)", 340), ("大 (440)", 440)] {
            let item = NSMenuItem(title: label, action: #selector(selectSize(_:)), keyEquivalent: "")
            item.tag = size
            item.target = self
            item.state = Int(currentSize) == size ? .on : .off
            sizeMenu.addItem(item)
        }
        sizeRoot.submenu = sizeMenu
        menu.addItem(sizeRoot)

        menu.addItem(.separator())

        let ctItem = NSMenuItem(title: "クリック透過 (背景操作優先)", action: #selector(toggleClickThrough), keyEquivalent: "")
        ctItem.target = self
        ctItem.state = clickThrough ? .on : .off
        menu.addItem(ctItem)

        let watchItem = NSMenuItem(title: "scratchpad.md 自動連動", action: #selector(toggleWatch), keyEquivalent: "")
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
        let charCount = max(1, MetalMatter.split(text).count)
        let repeats = max(1, min(32, Int(ceil(96.0 / Double(charCount)))))
        let assoc = association.ingest(text, now: renderer.matter.state.time)
        let explicitShape = MetalShape.inText(text)
        let ink = MetalInk.inText(text) ?? assoc.ink
        let res = renderer.matter.add(text, repeatCount: repeats, ink: ink)
        if let explicitShape {
            association.setManualShape(explicitShape, now: renderer.matter.state.time)
            renderer.accentInk = ink
            renderer.changeShape(explicitShape)
        } else if assoc.switched {
            renderer.accentInk = assoc.ink
            renderer.changeShape(assoc.shape)
        }
        try? renderer.rebuild()
        renderer.poke()
        if res.added > 0 {
            let tag = sourceLabel == "scratchpad" ? "連動" : (sourceLabel == "input" ? "追加" : sourceLabel)
            flashStatus("\(tag): \(renderer.matter.state.shape.label)")
        }
        refreshStatusMenu()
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
        renderer.changeShape(shape)
        renderer.poke()
        flashStatus(shape.label)
        refreshStatusMenu()
    }

    @objc private func selectStyle(_ sender: NSMenuItem) {
        guard let s = MascotVisualStyle(rawValue: sender.tag) else { return }
        renderer.setStyle(s)
        flashStatus(s.label)
        refreshStatusMenu()
    }

    @objc private func selectSize(_ sender: NSMenuItem) {
        let next = CGFloat(sender.tag)
        currentSize = next
        var f = panel.frame
        let centerX = f.midX
        let minY = f.minY
        f = NSRect(x: centerX - next / 2, y: minY, width: next, height: next)
        panel.setFrame(f, display: true)
        renderer.resize()
        refreshStatusMenu()
    }

    @objc private func toggleClickThrough() {
        clickThrough.toggle()
        panel.ignoresMouseEvents = clickThrough
        flashStatus(clickThrough ? "クリック透過 ON" : "クリック透過 OFF")
        refreshStatusMenu()
    }

    @objc private func toggleWatch() {
        watchEnabled.toggle()
        flashStatus(watchEnabled ? "自動連動 ON" : "自動連動 OFF")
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
        renderer.matter = MetalMatter()
        try? renderer.rebuild()
        renderer.changeShape(.jellyfish)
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
