import AppKit
import Foundation
import Observation
import OSLog
import Sparkle

@Observable
final class UpdateManager {
    private nonisolated static let logger = Logger(subsystem: "com.kondo.app", category: "UpdateManager")

    private var updaterController: SPUStandardUpdaterController?
    private var canCheckObservation: NSKeyValueObservation?
    private var lastCheckObservation: NSKeyValueObservation?

    var canCheckForUpdates: Bool = false
    var isConfigured: Bool = false
    var lastUpdateCheckDate: Date?

    var automaticallyChecksForUpdates: Bool {
        get {
            updaterController?.updater.automaticallyChecksForUpdates ?? true
        }
        set {
            updaterController?.updater.automaticallyChecksForUpdates = newValue
        }
    }

    var automaticallyDownloadsUpdates: Bool {
        get {
            updaterController?.updater.automaticallyDownloadsUpdates ?? true
        }
        set {
            updaterController?.updater.automaticallyDownloadsUpdates = newValue
        }
    }

    var currentVersionDisplay: String {
        let info = Bundle.main.infoDictionary
        let short = (info?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
        let build = (info?["CFBundleVersion"] as? String) ?? "1"
        return "v\(short) (\(build))"
    }

    func start() {
        guard updaterController == nil else { return }

        let bundleURL = Bundle.main.bundleURL
        let info = Bundle.main.infoDictionary
        let feedURL = (info?["SUFeedURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pubKey = (info?["SUPublicEDKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard bundleURL.pathExtension == "app", !feedURL.isEmpty, !pubKey.isEmpty else {
            isConfigured = false
            Self.logger.info("Sparkle updater skipped (not running from configured .app bundle)")
            return
        }

        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        updaterController = controller
        isConfigured = true

        let updater = controller.updater
        canCheckForUpdates = updater.canCheckForUpdates
        lastUpdateCheckDate = updater.lastUpdateCheckDate

        canCheckObservation = updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, change in
            let canCheck = change.newValue ?? false
            Task { @MainActor [weak self] in
                self?.canCheckForUpdates = canCheck
            }
        }
        lastCheckObservation = updater.observe(\.lastUpdateCheckDate, options: [.new]) { [weak self] _, change in
            let checkDate = change.newValue ?? nil
            Task { @MainActor [weak self] in
                self?.lastUpdateCheckDate = checkDate
            }
        }
        Self.logger.info("Sparkle updater started (feed: \(feedURL))")
    }

    func checkForUpdates() {
        guard let controller = updaterController else { return }
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }
}
