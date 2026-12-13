import AppKit
import Foundation
import KondoCore
import SwiftUI

final class KondoAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let state = AppState()
    private var onboardingWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        updateMenuBarItem(visible: state.config.showMenuBarIcon)
        state.updateManager.start()

        if state.config.onboardingCompleted {
            NSApp.setActivationPolicy(.accessory)
            state.startServices()
        } else {
            NSApp.setActivationPolicy(.regular)
            showOnboardingWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if state.config.onboardingCompleted {
            showSettingsWindow()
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
        Task.detached { [self, engine = state.engine] in
            await engine.shutdown()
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

        let rootView = OnboardingView(state: state) { [weak self] in
            self?.onboardingWindow?.close()
            self?.onboardingWindow = nil
            self?.updateMenuBarItem(visible: self?.state.config.showMenuBarIcon ?? false)
            NSApp.setActivationPolicy(.accessory)
        }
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
        if let existing = settingsWindow {
            NSApp.setActivationPolicy(.regular)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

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
        if state.config.onboardingCompleted { state.search.toggle(state: state) }
        else { showOnboardingWindow() }
    }

    private func updateMenuBarItem(visible: Bool) {
        if visible {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                item.button?.image = KondoIcon.menuBarImage()
                let menu = NSMenu()
                let search = NSMenuItem(title: "Find a File…", action: #selector(toggleSearch), keyEquivalent: "")
                search.target = self
                menu.addItem(search)
                menu.addItem(.separator())
                let settingsItem = NSMenuItem(title: "Open Kondo Settings…", action: #selector(showSettingsWindow), keyEquivalent: ",")
                settingsItem.target = self
                menu.addItem(settingsItem)
                let updatesItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
                updatesItem.target = self
                menu.addItem(updatesItem)
                menu.addItem(.separator())
                let quitItem = NSMenuItem(title: "Quit Kondo", action: #selector(quitApp), keyEquivalent: "q")
                quitItem.target = self
                menu.addItem(quitItem)
                item.menu = menu
                statusItem = item
            }
        } else if let existing = statusItem {
            NSStatusBar.system.removeStatusItem(existing)
            statusItem = nil
        }
    }

    @objc private func checkForUpdates() {
        state.updateManager.checkForUpdates()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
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
