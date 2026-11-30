import AppKit
import ApplicationServices
import Foundation

func isSecureAXElement(role: String?, subrole: String?) -> Bool {
    if let r = role, r.localizedCaseInsensitiveContains("Secure") { return true }
    if let s = subrole, s.localizedCaseInsensitiveContains("Secure") { return true }
    return false
}

func isExcludedAppBundle(_ bundleId: String?, customExcluded: Set<String> = []) -> Bool {
    guard let id = bundleId?.lowercased(), !id.isEmpty else { return false }
    if id == "org.glyphmatter.mascot.v1" { return true }
    if customExcluded.contains(where: { $0.lowercased() == id }) { return true }
    let sensitiveTokens = ["1password", "bitwarden", "keepass", "keychainaccess", "apple.passwords", "dashlane", "lastpass"]
    return sensitiveTokens.contains(where: { id.contains($0) })
}

func extractEnterText(baseline: String, cachedBefore: String, nowVal: String, afterVal: String) -> (emit: String, nextBaseline: String) {
    let candidate = !nowVal.isEmpty ? nowVal : cachedBefore

    // Case 1: Chat/search input cleared or drastically shrunk after Enter submit
    let cleared = afterVal.isEmpty && !candidate.isEmpty
    let shrunk = !candidate.isEmpty && afterVal.count + 2 < candidate.count && afterVal.count <= 4
    if cleared || shrunk {
        let delta = computeTextDelta(prev: baseline, next: candidate)
        let raw = delta.isEmpty ? candidate : delta
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let bounded = trimmed.count > 512 ? String(trimmed.suffix(512)) : trimmed
        return (bounded, afterVal)
    }

    // Case 2: Editor / multi-line box / IME confirmation grew on Enter
    let grownDelta = computeTextDelta(prev: baseline, next: afterVal)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if !grownDelta.isEmpty && grownDelta.count <= 512 {
        return (grownDelta, afterVal)
    }

    // Case 3: No clear newly entered text (first focus or pure navigation)
    return ("", afterVal)
}

final class GlobalEnterBridge {
    private var monitor: Any?
    private var permissionTimer: DispatchSourceTimer?
    private var lastElementKey: String = ""
    private var baseline: String = ""
    private var cachedBefore: String = ""
    private var lastCacheAt: TimeInterval = 0
    private var lastEmitText: String = ""
    private var lastEmitAt: TimeInterval = 0

    var customExcludedBundles: Set<String> = []
    private(set) var isMonitoring = false
    var onSubmit: ((String, String) -> Void)?
    var onTrustChanged: ((Bool) -> Void)?

    static func isTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    static func requestPermissionAndOpenSettings() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func start() -> Bool {
        guard Self.isTrusted() else {
            beginPermissionPolling()
            return false
        }
        stopPermissionPolling()
        guard monitor == nil else {
            isMonitoring = true
            return true
        }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKeyDown(event)
        }
        isMonitoring = (monitor != nil)
        return isMonitoring
    }

    func stop() {
        if let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
        stopPermissionPolling()
        isMonitoring = false
    }

    private func beginPermissionPolling() {
        guard permissionTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1.2, repeating: 1.2)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if Self.isTrusted() {
                self.stopPermissionPolling()
                _ = self.start()
                self.onTrustChanged?(true)
            }
        }
        t.resume()
        permissionTimer = t
    }

    private func stopPermissionPolling() {
        permissionTimer?.cancel()
        permissionTimer = nil
    }

    private func handleKeyDown(_ event: NSEvent) {
        let isReturn = (event.keyCode == 36 || event.keyCode == 76)
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        let now = ProcessInfo.processInfo.systemUptime

        if !isReturn {
            if now - lastCacheAt >= 0.25 {
                lastCacheAt = now
                if let snap = readFocusedText() {
                    if snap.elementKey != lastElementKey {
                        lastElementKey = snap.elementKey
                        baseline = snap.text
                        cachedBefore = snap.text
                    } else {
                        cachedBefore = snap.text
                    }
                }
            }
            return
        }

        // Ignore shortcut combos like Cmd+Enter / Ctrl+Enter? Wait: Cmd+Enter often sends in ChatGPT/Slack!
        // Only ignore Option+Enter / Ctrl+Enter; allow plain Enter and Cmd+Enter.
        if mods.contains(.option) || mods.contains(.control) { return }

        guard let beforeSnap = readFocusedText() else { return }
        if beforeSnap.elementKey != lastElementKey {
            lastElementKey = beforeSnap.elementKey
            baseline = ""
            cachedBefore = beforeSnap.text
        }
        let capturedKey = beforeSnap.elementKey
        let capturedApp = beforeSnap.appName
        let capturedBaseline = baseline
        let capturedCached = cachedBefore
        let capturedNow = beforeSnap.text

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) { [weak self] in
            guard let self, self.isMonitoring else { return }
            let afterSnap = self.readFocusedText()
            let afterText: String
            if let a = afterSnap, a.elementKey == capturedKey {
                afterText = a.text
            } else {
                afterText = ""
            }

            let res = extractEnterText(
                baseline: capturedBaseline,
                cachedBefore: capturedCached,
                nowVal: capturedNow,
                afterVal: afterText
            )
            self.baseline = res.nextBaseline
            self.cachedBefore = res.nextBaseline

            let t = ProcessInfo.processInfo.systemUptime
            if !res.emit.isEmpty && !(res.emit == self.lastEmitText && (t - self.lastEmitAt) < 1.2) {
                self.lastEmitText = res.emit
                self.lastEmitAt = t
                self.onSubmit?(res.emit, capturedApp)
            }
        }
    }

    private func readFocusedText() -> (elementKey: String, appName: String, text: String)? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return nil }
        if isExcludedAppBundle(frontApp.bundleIdentifier, customExcluded: customExcludedBundles) {
            return nil
        }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard err == .success, let rawEl = focusedRef, CFGetTypeID(rawEl) == AXUIElementGetTypeID() else {
            return nil
        }
        let el = rawEl as! AXUIElement

        let role = copyStringAttr(el, kAXRoleAttribute as CFString)
        let subrole = copyStringAttr(el, kAXSubroleAttribute as CFString)
        if isSecureAXElement(role: role, subrole: subrole) {
            return nil
        }

        let elemHash = CFHash(el)
        let key = "\(frontApp.processIdentifier):\(role ?? "unknown"):\(elemHash)"
        let appName = frontApp.localizedName ?? "App"

        // Fast bounded O(1) read around caret for large editors (VS Code / Notes / etc.)
        if let bounded = readBoundedAroundCaret(el) {
            return (key, appName, bounded)
        }

        // Fallback to full kAXValueAttribute if short enough
        if let val = copyStringAttr(el, kAXValueAttribute as CFString) {
            let trimmed = val.count > 4096 ? String(val.suffix(512)) : val
            return (key, appName, trimmed)
        }

        return nil
    }

    private func copyStringAttr(_ el: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &ref) == .success, let str = ref as? String else {
            return nil
        }
        return str
    }

    private func readBoundedAroundCaret(_ el: AXUIElement) -> String? {
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let axVal = rangeRef,
              CFGetTypeID(axVal) == AXValueGetTypeID() else {
            return nil
        }
        var cfRange = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axVal as! AXValue, .cfRange, &cfRange), cfRange.location > 0 else {
            return nil
        }
        let start = max(0, cfRange.location - 240)
        let len = cfRange.location - start
        if len == 0 { return "" }
        var windowRange = CFRange(location: start, length: len)
        guard let paramRange = AXValueCreate(.cfRange, &windowRange) else { return nil }
        var sliceRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            el,
            kAXStringForRangeParameterizedAttribute as CFString,
            paramRange,
            &sliceRef
        ) == .success, let slice = sliceRef as? String else {
            return nil
        }
        return slice
    }

    deinit {
        stop()
    }
}
