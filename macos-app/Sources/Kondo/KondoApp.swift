import AppKit
import Foundation
import KondoCore
import SwiftUI

final class KondoAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate, NSMenuDelegate {
    private let state = AppState()
    private var onboardingWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var activationPopover: NSPopover?
    private var activationPanel: NSPanel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        updateMenuBarItem(visible: state.config.showMenuBarIcon)
        observeStatusItemInputs()
        state.updateManager.start()
        state.installModel()

        if state.config.onboardingCompleted {
            NSApp.setActivationPolicy(.accessory)
            state.startServices()
        } else {
            NSApp.setActivationPolicy(.regular)
            // Search works with no model and no permissions, so the shortcut is
            // live during onboarding instead of waiting for it to finish.
            state.search.start()
            showOnboardingWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if state.config.onboardingCompleted {
            // Downloads shows organizing setup when it isn't done; organizing outranks the upload helper.
            openSettings(pane: !state.isModelReady ? .downloads : state.uploadHelperNeedsAccessibility ? .uploads : nil)
        } else {
            showOnboardingWindow()
        }
        return true
    }

    private var quitting = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        quitting = true
        state.stopServices()
        // AppKit waits in a modal run loop. A quit invoked from a main-actor
        // task can prevent the main dispatch queue from draining until we reply.
        let timeout = Timer(timeInterval: 5, repeats: false) { [self] _ in
            MainActor.assumeIsolated { self.finishQuit() }
        }
        RunLoop.main.add(timeout, forMode: .modalPanel)
        Task.detached { [self, engine = state.engine, embeddingEngine = state.embeddingEngine] in
            await engine.shutdown()
            await embeddingEngine.shutdown()
            RunLoop.main.perform(inModes: [.modalPanel]) {
                MainActor.assumeIsolated { self.finishQuit() }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        return .terminateLater
    }

    private func finishQuit() {
        guard quitting else { return }
        quitting = false
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow else { return }
        if closed === onboardingWindow {
            onboardingWindow = nil
        } else if closed === settingsWindow {
            settingsWindow = nil
        }
        if onboardingWindow == nil && settingsWindow == nil {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func showOnboardingWindow() {
        if let existing = onboardingWindow {
            NSApp.setActivationPolicy(.regular)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = OnboardingView(
            state: state,
            onMenuBarVisibilityChanged: { [weak self] visible in
                self?.updateMenuBarItem(visible: visible)
            },
            onFinish: { [weak self] in
                guard let self else { return }
                self.onboardingWindow?.close()
                self.onboardingWindow = nil
                self.updateMenuBarItem(visible: self.state.config.showMenuBarIcon)
                NSApp.setActivationPolicy(.accessory)
                // Let the window finish closing and the activation policy settle before anchoring
                // the summary to the status item.
                DispatchQueue.main.async { self.showActivationSummary() }
            }
        )
        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        window.isReleasedWhenClosed = false
        window.title = "Welcome to Kondo"
        window.styleMask = [.titled, .closable]
        window.center()
        window.delegate = self
        onboardingWindow = window

        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func showSettingsWindow() {
        openSettings(pane: nil)
    }

    private func openSettings(pane: SettingsView.Pane?) {
        dismissActivationSummary()
        if let existing = settingsWindow {
            if let pane { state.settingsPane = pane }
            NSApp.setActivationPolicy(.regular)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        state.settingsPane = pane ?? .downloads
        let rootView = SettingsView(state: state) { [weak self] showIcon in
            self?.updateMenuBarItem(visible: showIcon)
        }
        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        window.isReleasedWhenClosed = false
        window.title = "Kondo Settings"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.center()
        window.delegate = self
        settingsWindow = window

        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func toggleSearch() {
        // During onboarding the hotkey can already be live, so a registered
        // shortcut opens search rather than bouncing back to the setup window.
        if state.search.registered || state.config.onboardingCompleted {
            state.search.toggle(state: state)
        } else {
            showOnboardingWindow()
        }
    }

    // MARK: - Menu bar

    private func updateMenuBarItem(visible: Bool) {
        if visible {
            if statusItem == nil {
                statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            }
            refreshStatusItem()
        } else if let existing = statusItem {
            if activationPopover != nil { dismissActivationSummary() }
            NSStatusBar.system.removeStatusItem(existing)
            statusItem = nil
        }
    }

    /// Keeps the icon's attention dot and tooltip current. The menu itself is rebuilt on open.
    private func observeStatusItemInputs() {
        withObservationTracking {
            _ = attentionReasons
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshStatusItem()
                self?.observeStatusItemInputs()
            }
        }
    }

    /// Things that need the user. An install in progress or a first attempt isn't one of them.
    private var attentionReasons: [String] {
        guard state.config.onboardingCompleted else { return [] }
        var reasons: [String] = []
        if state.modelInstallStalled { reasons.append("organizing is paused until setup finishes") }
        if state.uploadHelperNeedsAccessibility { reasons.append("the upload helper needs Accessibility access") }
        if state.needsActionCount > 0 {
            reasons.append("\(state.needsActionCount) \(state.needsActionCount == 1 ? "file needs" : "files need") action")
        }
        return reasons
    }

    private func refreshStatusItem() {
        guard let item = statusItem else { return }
        let reasons = attentionReasons
        item.button?.image = KondoIcon.menuBarImage(needsAttention: !reasons.isEmpty)
        item.button?.toolTip = reasons.isEmpty ? "Kondo" : "Kondo: " + reasons.joined(separator: "; ")
        if item.menu == nil {
            let menu = NSMenu()
            menu.delegate = self
            item.menu = menu
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        menu.removeAllItems()
        let warning = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
        let onboarded = state.config.onboardingCompleted
        if onboarded && !state.isModelReady {
            if state.isDownloadingModel {
                let percent = state.modelDownloadPercent.map { " \($0)%" } ?? ""
                let installing = NSMenuItem(title: "Getting Ready to Organize…\(percent)", action: nil, keyEquivalent: "")
                installing.isEnabled = false
                menu.addItem(installing)
            } else {
                let retry = NSMenuItem(title: "Finish Setting Up Kondo",
                                       action: #selector(installModel), keyEquivalent: "")
                retry.target = self
                retry.image = warning
                retry.toolTip = state.downloadError
                menu.addItem(retry)
            }
        }
        if onboarded && state.uploadHelperNeedsAccessibility {
            let allow = NSMenuItem(title: "Allow Accessibility for Upload Helper…",
                                   action: #selector(allowAccessibility), keyEquivalent: "")
            allow.target = self
            allow.image = warning
            menu.addItem(allow)
        }
        if onboarded, state.needsActionCount > 0 {
            let needing = state.needsActionCount
            let actions = NSMenuItem(
                title: needing == 1 ? "1 File Needs Action…" : "\(needing) Files Need Action…",
                action: #selector(openActionsPane), keyEquivalent: ""
            )
            actions.target = self
            actions.image = NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: nil)
            menu.addItem(actions)
        }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        let search = NSMenuItem(title: onboarded ? "Find a File…" : "Finish Setting Up Kondo…",
                                action: #selector(toggleSearch), keyEquivalent: "")
        if onboarded && state.search.registered {
            search.keyEquivalent = state.search.shortcut.menuKeyEquivalent
            search.keyEquivalentModifierMask = state.search.shortcut.menuModifiers
        }
        search.target = self
        menu.addItem(search)
        menu.addItem(.separator())
        if onboarded {
            let settingsItem = NSMenuItem(title: "Open Kondo Settings…", action: #selector(showSettingsWindow), keyEquivalent: ",")
            settingsItem.target = self
            menu.addItem(settingsItem)
        }
        let updatesItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        updatesItem.target = self
        menu.addItem(updatesItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit Kondo", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func installModel() {
        state.installModel()
    }

    @objc private func openActionsPane() {
        openSettings(pane: .actions)
    }

    @objc private func allowAccessibility() {
        state.requestAccessibilityPermission()
    }

    @objc private func checkForUpdates() {
        state.updateManager.checkForUpdates()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - First-run activation summary

    private func showActivationSummary() {
        dismissActivationSummary()
        NSApp.activate(ignoringOtherApps: true)

        // Menu bar managers and the notch can hide the item; a popover anchored there would be invisible.
        if let button = statusItem?.button, let itemWindow = button.window,
           itemWindow.occlusionState.contains(.visible),
           NSScreen.screens.contains(where: { $0.frame.intersects(itemWindow.frame) }) {
            let view = ActivationSummaryView(state: state, isFloating: false) { [weak self] in
                self?.dismissActivationSummary()
            }
            let hosting = NSHostingController(rootView: view)
            hosting.sizingOptions = .preferredContentSize
            let popover = NSPopover()
            // Stays up while the user detours to System Settings, so they can watch the upload
            // helper flip to Ready; Done, Escape, or opening Settings closes it.
            popover.behavior = .applicationDefined
            popover.contentViewController = hosting
            popover.delegate = self
            activationPopover = popover
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            return
        }

        let view = ActivationSummaryView(state: state, isFloating: true) { [weak self] in
            self?.dismissActivationSummary()
        }
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = .preferredContentSize
        let panel = KeyablePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                           backing: .buffered, defer: false)
        panel.contentViewController = hosting
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        let size = hosting.view.fittingSize
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            // Top-right, where macOS shows notifications and menu bar extras.
            panel.setFrame(NSRect(x: area.maxX - size.width - 16, y: area.maxY - size.height - 12,
                                  width: size.width, height: size.height), display: true)
        }
        activationPanel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    private func dismissActivationSummary() {
        if let popover = activationPopover {
            activationPopover = nil
            popover.performClose(nil)
        }
        if let panel = activationPanel {
            activationPanel = nil
            panel.orderOut(nil)
            panel.contentViewController = nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        if (notification.object as? NSPopover) === activationPopover {
            activationPopover = nil
        }
    }
}

@main
struct KondoMain {
    static func main() {
        if CommandLine.arguments.contains("--check-only") {
            print("ok")
            return
        }
        let app = NSApplication.shared
        let delegate = KondoAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
