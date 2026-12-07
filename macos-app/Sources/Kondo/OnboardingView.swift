import AppKit
import KondoCore
import SwiftUI

struct OnboardingView: View {
    @Bindable var state: AppState
    let onFinish: () -> Void

    @State private var currentStep = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch currentStep {
                    case 0:
                        stepOneDownloadsAndTagging
                    case 1:
                        stepTwoAccessibility
                    default:
                        stepThreeModelAndLogin
                    }
                }
                .padding(24)
            }
            Divider()
            footer
        }
        .frame(width: 560, height: 470)
    }

    private var header: some View {
        HStack(spacing: 12) {
            appIconView
            VStack(alignment: .leading, spacing: 2) {
                Text("Welcome to Kondo")
                    .font(.title2.weight(.semibold))
                Text("Step \(currentStep + 1) of 3 — Local Finder Tagging & Smart Upload Picker")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    @ViewBuilder
    private var appIconView: some View {
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
           let iconImage = NSImage(contentsOf: iconURL) {
            Image(nsImage: iconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 44, height: 44)
        } else if let appIcon = NSApp.applicationIconImage {
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .frame(width: 44, height: 44)
        } else {
            Image(systemName: "sun.horizon.fill")
                .font(.system(size: 32))
                .foregroundStyle(.tint)
        }
    }

    private var stepOneDownloadsAndTagging: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("1. Downloads & Tagging Policy")
                .font(.headline)

            Text("Kondo watches your Downloads folder locally on your Mac. By default, it keeps your folder flat, applies colored macOS Finder tags, and never renames your files.")
                .foregroundStyle(.secondary)

            GroupBox {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Downloads Folder Access")
                            .font(.subheadline.weight(.medium))
                        Text(state.config.watchDirectoryPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if state.hasDownloadsAccess {
                        Label("Granted", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button("Grant Access") {
                            state.checkDownloadsFolderAccess()
                        }
                    }
                }
                .padding(6)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Organization Mode")
                    .font(.subheadline.weight(.medium))
                Picker("Organization Mode", selection: $state.config.mode) {
                    ForEach(OrganizationMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .onChange(of: state.config.mode) { _, _ in
                    state.saveConfig()
                }
                Text(state.config.mode.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle("Also add a red \"Sensitive\" tag to tax, banking, and credential files", isOn: $state.config.tagSensitive)
                .onChange(of: state.config.tagSensitive) { _, _ in
                    state.saveConfig()
                }
        }
    }

    private var stepTwoAccessibility: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("2. Browser Upload Detector")
                .font(.headline)

            Text("When you click \"Upload Resume\" or \"Attach Receipt\" in Chrome, Arc, Safari, or Firefox, Kondo detects the file picker, filters by the matching Finder tag, and floats a 1-click shelf of your latest files.")
                .foregroundStyle(.secondary)

            GroupBox {
                HStack(spacing: 12) {
                    Image(systemName: state.isAccessibilityTrusted ? "checkmark.shield.fill" : "hand.raised.circle")
                        .font(.title2)
                        .foregroundStyle(state.isAccessibilityTrusted ? .green : .orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Accessibility Permission")
                            .font(.subheadline.weight(.medium))
                        Text(
                            state.isAccessibilityTrusted
                                ? "Enabled — Kondo can detect upload buttons and auto-filter file dialogs."
                                : "Optional — click below to enable in System Settings. Kondo will never nag you on reboot."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !state.isAccessibilityTrusted {
                        Button("Grant Permission…") {
                            state.requestAccessibilityPermission()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(8)
            }

            Toggle("Auto-filter file dialogs by predicted tag", isOn: $state.config.autoFilterOpenPanel)
                .onChange(of: state.config.autoFilterOpenPanel) { _, _ in
                    state.saveConfig()
                }
        }
    }

    private var stepThreeModelAndLogin: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("3. Local AI Model (100% On-Device)")
                .font(.headline)

            Text("Kondo uses LiquidAI d1-2B (~1.3 GB) running privately on your Mac to classify PDFs, screenshots, photos, and receipts. No files ever leave your computer.")
                .foregroundStyle(.secondary)

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("LiquidAI d1-2B (GGUF + Vision)")
                                .font(.subheadline.weight(.medium))
                            Text(state.isModelReady ? "Downloaded and ready" : "~1.3 GB one-time download")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if state.isModelReady {
                            Label("Ready", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else if state.isDownloadingModel {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Button("Download Model") {
                                state.downloadModel()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }

                    if let progress = state.downloadProgress, state.isDownloadingModel {
                        ProgressView(value: progress.fractionCompleted)
                        Text("Downloading \(progress.currentFile) (\(Int(progress.fractionCompleted * 100))%)…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let error = state.downloadError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(8)
            }

            Toggle("Start Kondo automatically when I log in", isOn: Binding(
                get: { state.config.launchAtLogin },
                set: { state.setLaunchAtLogin($0) }
            ))

            Toggle("Show icon in menu bar (off by default — stays invisible)", isOn: $state.config.showMenuBarIcon)
                .onChange(of: state.config.showMenuBarIcon) { _, _ in
                    state.saveConfig()
                }
        }
    }

    private var footer: some View {
        HStack {
            if currentStep > 0 {
                Button("Back") {
                    currentStep -= 1
                }
            }
            Spacer()
            if currentStep < 2 {
                Button("Continue") {
                    currentStep += 1
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("Start Kondo") {
                    state.completeOnboarding()
                    onFinish()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }
}
