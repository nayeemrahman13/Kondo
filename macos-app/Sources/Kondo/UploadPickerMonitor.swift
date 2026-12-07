@preconcurrency import ApplicationServices
import Cocoa
import Foundation
import KondoCore
import OSLog
import SwiftUI

private struct ClickSnapshot: Sendable {
    let timestamp: Date
    let appName: String
    let windowTitle: String
    let pageURL: String
    let buttonLabel: String
    let nearbyText: String
}

private let browserHints: [String] = [
    "chrome", "arc", "brave", "edge", "safari", "firefox",
    "opera", "zen", "dia", "vivaldi", "chromium",
]

// MARK: - Accessibility Utilities

enum AccessibilityTools {
    static func isTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    /// Only call when the user explicitly clicks the permission button in Onboarding or Settings.
    @discardableResult
    static func requestPermissionAndOpenSettings() -> Bool {
        let promptKey = "AXTrustedCheckOptionPrompt"
        let opts = [promptKey: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(opts)
        if !trusted {
            openAccessibilitySettingsPane()
        }
        return trusted
    }

    static func openAccessibilitySettingsPane() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

private func axAttributeString(_ element: AXUIElement, _ attribute: String) -> String? {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard err == .success, let value else { return nil }
    if let s = value as? String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    if let url = value as? URL {
        let s = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
    return nil
}

private func axAttributeBool(_ element: AXUIElement, _ attribute: String) -> Bool {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard err == .success, let value else { return false }
    if let b = value as? Bool { return b }
    if let n = value as? NSNumber { return n.boolValue }
    return false
}

private func axAttributeElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard err == .success, let value else { return nil }
    guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return unsafeDowncast(value, to: AXUIElement.self)
}

private func axAttributeChildren(_ element: AXUIElement, _ attribute: String = kAXChildrenAttribute) -> [AXUIElement] {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard err == .success, let arr = value as? [AnyObject] else { return [] }
    return arr.compactMap { item in
        CFGetTypeID(item) == AXUIElementGetTypeID() ? unsafeDowncast(item, to: AXUIElement.self) : nil
    }
}

private func axFrame(_ element: AXUIElement) -> CGRect? {
    var posVal: CFTypeRef?
    var sizeVal: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal) == .success,
          AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeVal) == .success,
          let posVal, let sizeVal else { return nil }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(unsafeDowncast(posVal, to: AXValue.self), .cgPoint, &pt),
          AXValueGetValue(unsafeDowncast(sizeVal, to: AXValue.self), .cgSize, &sz) else {
        return nil
    }
    return CGRect(origin: pt, size: sz)
}

private func axLabel(for element: AXUIElement) -> String? {
    for attr in [
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute,
        kAXHelpAttribute,
        "AXPlaceholderValue",
    ] {
        if let text = axAttributeString(element, attr) {
            return text
        }
    }
    return nil
}

private func collectTree(_ root: AXUIElement, maxDepth: Int = 8, maxNodes: Int = 280) -> [AXUIElement] {
    var queue: [(AXUIElement, Int)] = [(root, 0)]
    var result: [AXUIElement] = []
    var idx = 0
    while idx < queue.count, result.count < maxNodes {
        let (node, depth) = queue[idx]
        idx += 1
        result.append(node)
        if depth < maxDepth {
            for child in axAttributeChildren(node) {
                queue.append((child, depth + 1))
            }
        }
    }
    return result
}

private func isBrowserApp(_ app: NSRunningApplication) -> Bool {
    let lowerName = (app.localizedName ?? "").lowercased()
    let lowerBundle = (app.bundleIdentifier ?? "").lowercased()
    return browserHints.contains(where: { lowerName.contains($0) || lowerBundle.contains($0) })
}

private func enableBrowserAccessibilityIfNeeded(_ app: NSRunningApplication, appElement: AXUIElement) {
    if isBrowserApp(app) {
        _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }
}

private func extractBrowserURL(from appElement: AXUIElement, hitElement: AXUIElement?) -> String {
    var current = hitElement
    for _ in 0..<8 {
        guard let el = current else { break }
        let role = axAttributeString(el, kAXRoleAttribute) ?? ""
        if role == "AXWebArea", let urlStr = axAttributeString(el, "AXURL") {
            return urlStr
        }
        current = axAttributeElement(el, kAXParentAttribute)
    }

    guard let win = axAttributeElement(appElement, kAXFocusedWindowAttribute) else {
        return ""
    }
    for node in collectTree(win, maxDepth: 6, maxNodes: 160) {
        let role = axAttributeString(node, kAXRoleAttribute) ?? ""
        if role == "AXWebArea", let urlStr = axAttributeString(node, "AXURL") {
            return urlStr
        }
        if role == kAXTextFieldRole || role == kAXComboBoxRole {
            let desc = (axAttributeString(node, kAXDescriptionAttribute) ?? "").lowercased()
            let ident = (axAttributeString(node, "AXIdentifier") ?? "").lowercased()
            if desc.contains("address") || desc.contains("url") || ident.contains("address") {
                if let val = axAttributeString(node, kAXValueAttribute) {
                    return val
                }
            }
        }
    }
    return ""
}

/// Strictly distinguishes genuine macOS NSOpenPanel dialogs from ordinary app windows (IDEs, Finder, browsers).
private func isLikelyOpenPanel(_ cand: AXUIElement, isXPCService: Bool) -> Bool {
    let role = axAttributeString(cand, kAXRoleAttribute) ?? ""
    let subrole = axAttributeString(cand, kAXSubroleAttribute) ?? ""
    let isSheetOrDialog = role == kAXSheetRole
        || role == "AXDialog"
        || subrole == kAXDialogSubrole
        || subrole == "AXSystemDialog"
    guard isSheetOrDialog || isXPCService else {
        return false
    }

    if axAttributeBool(cand, kAXMinimizedAttribute) {
        return false
    }
    guard let frame = axFrame(cand), frame.width >= 240, frame.height >= 180 else {
        return false
    }

    let nodes = collectTree(cand, maxDepth: 7, maxNodes: 220)
    var hasFileList = false
    var hasCancelButton = false
    var hasConfirmButton = false
    var hasPanelMarker = isXPCService

    for node in nodes {
        let nRole = axAttributeString(node, kAXRoleAttribute) ?? ""
        let nSubrole = axAttributeString(node, kAXSubroleAttribute) ?? ""
        let nIdent = (axAttributeString(node, "AXIdentifier") ?? "").lowercased()

        if nRole == kAXOutlineRole || nRole == kAXBrowserRole {
            hasFileList = true
        } else if nRole == kAXButtonRole {
            let btnTitle = (axAttributeString(node, kAXTitleAttribute) ?? "").lowercased()
            if btnTitle == "cancel" {
                hasCancelButton = true
            } else if ["open", "upload", "choose", "select", "attach"].contains(btnTitle) {
                hasConfirmButton = true
            }
        }

        if nSubrole == kAXSearchFieldSubrole
            || nRole == kAXPopUpButtonRole
            || nIdent.contains("nsnav")
            || nIdent.contains("open-panel")
            || nIdent.contains("sidebar") {
            hasPanelMarker = true
        }

        if hasFileList && hasCancelButton && hasConfirmButton && hasPanelMarker {
            return true
        }
    }

    return false
}

private func findOpenPanelInApp(
    _ app: NSRunningApplication,
    isXPCService: Bool
) -> (panel: AXUIElement, appElement: AXUIElement)? {
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    var roots: [AXUIElement] = []
    if let focused = axAttributeElement(appEl, kAXFocusedWindowAttribute) {
        roots.append(focused)
    }
    for win in axAttributeChildren(appEl, kAXWindowsAttribute) {
        if !roots.contains(where: { CFEqual($0, win) }) {
            roots.append(win)
        }
    }

    for root in roots {
        let candidates = [root] + axAttributeChildren(root)
        for cand in candidates {
            if isLikelyOpenPanel(cand, isXPCService: isXPCService) {
                return (cand, appEl)
            }
        }
    }
    return nil
}

private func findOpenPanel(
    frontmost app: NSRunningApplication,
    allowXPCFallback: Bool
) -> (panel: AXUIElement, appElement: AXUIElement)? {
    if let direct = findOpenPanelInApp(app, isXPCService: false) {
        return direct
    }
    guard allowXPCFallback else { return nil }
    for running in NSWorkspace.shared.runningApplications {
        let bid = (running.bundleIdentifier ?? "").lowercased()
        if bid.contains("openandsavepanelservice") {
            if let xpcPanel = findOpenPanelInApp(running, isXPCService: true) {
                return xpcPanel
            }
        }
    }
    return nil
}

private func captureClickSnapshot(at screenPoint: CGPoint) -> ClickSnapshot? {
    guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
    let appName = app.localizedName ?? ""
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    enableBrowserAccessibilityIfNeeded(app, appElement: appEl)

    let windowTitle = axAttributeElement(appEl, kAXFocusedWindowAttribute)
        .flatMap { axAttributeString($0, kAXTitleAttribute) } ?? ""

    let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
    let axPoint = CGPoint(x: screenPoint.x, y: primaryHeight - screenPoint.y)

    var hit: AXUIElement?
    var buttonLabel = ""
    var nearbyText = ""

    if AXUIElementCopyElementAtPosition(appEl, Float(axPoint.x), Float(axPoint.y), &hit) == .success,
       let hit {
        buttonLabel = axLabel(for: hit) ?? ""
        var current: AXUIElement? = hit
        for _ in 0..<4 {
            guard let el = current else { break }
            if buttonLabel.isEmpty, let lbl = axLabel(for: el) {
                buttonLabel = lbl
            }
            if let parent = axAttributeElement(el, kAXParentAttribute) {
                if nearbyText.isEmpty {
                    let siblingTexts = axAttributeChildren(parent)
                        .prefix(6)
                        .compactMap { axLabel(for: $0) }
                    if !siblingTexts.isEmpty {
                        nearbyText = siblingTexts.joined(separator: " ")
                    }
                }
                current = parent
            } else {
                break
            }
        }
    }

    let pageURL = extractBrowserURL(from: appEl, hitElement: hit)
    return ClickSnapshot(
        timestamp: Date(),
        appName: appName,
        windowTitle: windowTitle,
        pageURL: pageURL,
        buttonLabel: buttonLabel,
        nearbyText: nearbyText
    )
}

@discardableResult
private func selectSidebarLabel(in panel: AXUIElement, candidateLabels: [String]) -> Bool {
    let targets = candidateLabels.flatMap { ["Downloads - \($0)", $0] }
    let nodes = collectTree(panel, maxDepth: 9, maxNodes: 380)
    for node in nodes {
        let role = axAttributeString(node, kAXRoleAttribute) ?? ""
        guard role == kAXRowRole || role == kAXCellRole || role == kAXStaticTextRole || role == kAXTextFieldRole else {
            continue
        }
        let text = axLabel(for: node) ?? ""
        if targets.contains(where: { $0.caseInsensitiveCompare(text) == .orderedSame }) {
            var targetRow: AXUIElement = node
            if role != kAXRowRole {
                var cur: AXUIElement? = node
                for _ in 0..<3 {
                    if let parent = cur.flatMap({ axAttributeElement($0, kAXParentAttribute) }) {
                        if (axAttributeString(parent, kAXRoleAttribute) ?? "") == kAXRowRole {
                            targetRow = parent
                            break
                        }
                        cur = parent
                    } else {
                        break
                    }
                }
            }
            if AXUIElementSetAttributeValue(targetRow, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
                AXUIElementPerformAction(targetRow, kAXPressAction as CFString)
                return true
            }
            if AXUIElementPerformAction(node, kAXPressAction as CFString) == .success {
                return true
            }
        }
    }
    return false
}

private func postReturnKey() {
    let src = CGEventSource(stateID: .hidSystemState)
    let keyReturn: CGKeyCode = 36
    if let down = CGEvent(keyboardEventSource: src, virtualKey: keyReturn, keyDown: true),
       let up = CGEvent(keyboardEventSource: src, virtualKey: keyReturn, keyDown: false) {
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}

@discardableResult
private func populateSearchField(in panel: AXUIElement, tag: String) -> Bool {
    let nodes = collectTree(panel, maxDepth: 7, maxNodes: 260)
    for node in nodes {
        let role = axAttributeString(node, kAXRoleAttribute) ?? ""
        let subrole = axAttributeString(node, kAXSubroleAttribute) ?? ""
        if subrole == kAXSearchFieldSubrole || (role == kAXTextFieldRole && subrole.lowercased().contains("search")) {
            _ = AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            let query = "tag:\(tag)" as CFTypeRef
            if AXUIElementSetAttributeValue(node, kAXValueAttribute as CFString, query) == .success {
                _ = AXUIElementPerformAction(node, kAXConfirmAction as CFString)
                Task {
                    try? await Task.sleep(for: .milliseconds(60))
                    postReturnKey()
                }
                return true
            }
        }
    }
    return false
}

private func navigatePanelToFile(_ path: String) {
    let pasteboard = NSPasteboard.general
    let previousClipboard = pasteboard.string(forType: .string)
    pasteboard.clearContents()
    pasteboard.setString(path, forType: .string)

    let src = CGEventSource(stateID: .hidSystemState)
    let keyG: CGKeyCode = 5
    let keyV: CGKeyCode = 9

    if let down = CGEvent(keyboardEventSource: src, virtualKey: keyG, keyDown: true),
       let up = CGEvent(keyboardEventSource: src, virtualKey: keyG, keyDown: false) {
        down.flags = [.maskCommand, .maskShift]
        up.flags = [.maskCommand, .maskShift]
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    Task {
        try? await Task.sleep(for: .milliseconds(140))
        if let down = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: false) {
            down.flags = [.maskCommand]
            up.flags = [.maskCommand]
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(for: .milliseconds(80))
        postReturnKey()
        try? await Task.sleep(for: .milliseconds(250))
        if let previousClipboard {
            pasteboard.clearContents()
            pasteboard.setString(previousClipboard, forType: .string)
        }
    }
}

// MARK: - Floating Shelf Panel

final class FloatingShelfController {
    private let panel: NSPanel
    var onFilterRequested: ((String) -> Void)?
    var onDismissed: (() -> Void)?

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 120),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]
    }

    func show(prediction: UploadPrediction, anchorFrame: CGRect?) {
        let shelfView = FloatingShelfView(
            prediction: prediction,
            onSelectFile: { [weak self] file in
                self?.hide()
                navigatePanelToFile(file.path)
            },
            onFilterTag: { [weak self] tag in
                self?.onFilterRequested?(tag)
            },
            onDismiss: { [weak self] in
                self?.hide()
                self?.onDismissed?()
            }
        )

        let hosting = NSHostingView(rootView: shelfView)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        let fitted = hosting.fittingSize
        let size = NSSize(width: max(380, fitted.width), height: max(48, fitted.height))

        let origin = clampedOrigin(for: size, anchorFrame: anchorFrame)
        panel.contentView = hosting
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
        panel.contentView = nil
    }

    private func clampedOrigin(for size: NSSize, anchorFrame: CGRect?) -> CGPoint {
        let primaryScreen = NSScreen.screens.first
        let primaryHeight = primaryScreen?.frame.height ?? 900
        let visible = (primaryScreen?.visibleFrame) ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x = visible.midX - size.width / 2
        var y = visible.maxY - size.height - 24

        if let anchorFrame {
            let cocoaTop = primaryHeight - anchorFrame.minY
            x = anchorFrame.minX
            y = cocoaTop + 10
        }

        let clampedX = min(max(x, visible.minX + 12), visible.maxX - size.width - 12)
        let clampedY = min(max(y, visible.minY + 12), visible.maxY - size.height - 12)
        return CGPoint(x: clampedX, y: clampedY)
    }
}

// MARK: - UploadPickerMonitor

final class UploadPickerMonitor {
    private static let logger = Logger(subsystem: "com.kondo.app", category: "UploadPickerMonitor")

    private let shelf = FloatingShelfController()
    private var globalClickMonitor: Any?
    private var workspaceObserver: NSObjectProtocol?
    private var pollTimer: Timer?
    private var lastClick: ClickSnapshot?
    private var handledPanelHash: Int?
    private var activePanel: AXUIElement?
    private var ownerPID: pid_t?
    private var isRunning = false

    private var configProvider: () -> KondoConfig
    private var engineProvider: () -> (any DecisionEngine)?
    var onPrediction: ((UploadPrediction) -> Void)?

    init(
        configProvider: @escaping () -> KondoConfig,
        engineProvider: @escaping () -> (any DecisionEngine)?
    ) {
        self.configProvider = configProvider
        self.engineProvider = engineProvider

        shelf.onFilterRequested = { [weak self] tag in
            guard let self, let panel = self.activePanel else { return }
            if !selectSidebarLabel(in: panel, candidateLabels: [tag]) {
                _ = populateSearchField(in: panel, tag: tag)
            }
        }
        shelf.onDismissed = { [weak self] in
            self?.activePanel = nil
        }
    }

    /// Starts passive monitoring. Never prompts for Accessibility permission on launch.
    func start() {
        guard !isRunning else { return }
        isRunning = true

        // Proactively enable browser AX on activation and immediately dismiss shelf on app switches.
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                guard let self, let app else { return }
                self.handleAppActivated(app)
            }
        }

        if let currentFront = NSWorkspace.shared.frontmostApplication, AccessibilityTools.isTrusted() {
            let appEl = AXUIElementCreateApplication(currentFront.processIdentifier)
            enableBrowserAccessibilityIfNeeded(currentFront, appElement: appEl)
        }

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            let loc = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self, AccessibilityTools.isTrusted() else { return }
                if let snap = captureClickSnapshot(at: loc) {
                    self.lastClick = snap
                }
            }
        }

        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        Self.logger.info("UploadPickerMonitor started")
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let observer = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            workspaceObserver = nil
        }
        pollTimer?.invalidate()
        pollTimer = nil
        dismissActivePanel()
        Self.logger.info("UploadPickerMonitor stopped")
    }

    private func handleAppActivated(_ app: NSRunningApplication) {
        if AccessibilityTools.isTrusted() {
            let appEl = AXUIElementCreateApplication(app.processIdentifier)
            enableBrowserAccessibilityIfNeeded(app, appElement: appEl)
        }
        let pid = app.processIdentifier
        let bid = (app.bundleIdentifier ?? "").lowercased()
        let isKondo = pid == ProcessInfo.processInfo.processIdentifier
        let isOpenPanelXPC = bid.contains("openandsavepanelservice")
        if let ownerPID, pid != ownerPID, !isKondo, !isOpenPanelXPC {
            dismissActivePanel()
        }
    }

    private func dismissActivePanel() {
        handledPanelHash = nil
        activePanel = nil
        ownerPID = nil
        shelf.hide()
    }

    private func tick() {
        guard AccessibilityTools.isTrusted() else { return }
        let config = configProvider()
        guard config.uploadHelperEnabled else {
            if handledPanelHash != nil {
                dismissActivePanel()
            }
            return
        }

        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        if front.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return
        }

        // Only allow XPC openAndSavePanelService lookup when a browser or recent click is active
        let recentClickActive = lastClick.map { Date().timeIntervalSince($0.timestamp) <= 5.0 } ?? false
        let allowXPC = isBrowserApp(front) || recentClickActive

        guard let found = findOpenPanel(frontmost: front, allowXPCFallback: allowXPC) else {
            if handledPanelHash != nil {
                dismissActivePanel()
            }
            return
        }

        let panelHash = Int(CFHash(found.panel))
        guard handledPanelHash != panelHash else { return }
        handledPanelHash = panelHash
        activePanel = found.panel
        ownerPID = front.processIdentifier

        let frame = axFrame(found.panel)
        let snapshot: ClickSnapshot
        if let click = lastClick, Date().timeIntervalSince(click.timestamp) <= 4.0 {
            snapshot = click
        } else {
            let frontEl = AXUIElementCreateApplication(front.processIdentifier)
            let winTitle = axAttributeElement(frontEl, kAXFocusedWindowAttribute)
                .flatMap { axAttributeString($0, kAXTitleAttribute) } ?? ""
            let urlStr = extractBrowserURL(from: frontEl, hitElement: nil)
            snapshot = ClickSnapshot(
                timestamp: Date(),
                appName: front.localizedName ?? "",
                windowTitle: winTitle,
                pageURL: urlStr,
                buttonLabel: "",
                nearbyText: ""
            )
        }

        let ctx = UploadContext(
            buttonLabel: snapshot.buttonLabel,
            windowTitle: snapshot.windowTitle,
            appName: snapshot.appName,
            nearbyText: snapshot.nearbyText,
            pageURL: snapshot.pageURL
        )
        let watchURL = config.watchDirectoryURL
        let autoFilter = config.autoFilterOpenPanel
        let autoSearch = config.autoSearchOpenPanel
        let engine = engineProvider()

        Task { [weak self] in
            let prediction = await UploadPredictor.predict(
                context: ctx,
                watchDirectoryURL: watchURL,
                config: config,
                engine: engine,
                useModel: false
            )
            guard let self,
                  self.handledPanelHash == panelHash,
                  let panel = self.activePanel else { return }

            self.onPrediction?(prediction)

            // Stay completely silent if there is no confident category match.
            guard !prediction.tags.isEmpty else {
                self.shelf.hide()
                return
            }

            if autoFilter {
                let selected = selectSidebarLabel(in: panel, candidateLabels: prediction.tags)
                if !selected, autoSearch, let firstTag = prediction.tags.first {
                    _ = populateSearchField(in: panel, tag: firstTag)
                }
            }
            self.shelf.show(prediction: prediction, anchorFrame: frame)
        }
    }
}
