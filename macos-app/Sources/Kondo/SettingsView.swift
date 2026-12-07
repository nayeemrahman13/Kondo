import KondoCore
import SwiftUI

struct SettingsView: View {
    @Bindable var state: AppState
    let onMenuBarVisibilityChanged: (Bool) -> Void

    var body: some View {
        TabView {
            generalTab
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }

            categoriesTab
                .tabItem {
                    Label("Categories", systemImage: "tag")
                }

            activityTab
                .tabItem {
                    Label("Activity", systemImage: "clock.arrow.circlepath")
                }
        }
        .frame(width: 620, height: 480)
    }

    private var generalTab: some View {
        Form {
            Section("Downloads & Tagging") {
                LabeledContent("Watched Folder") {
                    Text(state.config.watchDirectoryPath)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Picker("Organization Mode", selection: $state.config.mode) {
                    ForEach(OrganizationMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .onChange(of: state.config.mode) { _, _ in
                    state.saveConfig()
                }

                Toggle("Apply red \"Sensitive\" tag to private documents", isOn: $state.config.tagSensitive)
                    .onChange(of: state.config.tagSensitive) { _, _ in
                        state.saveConfig()
                    }

                HStack {
                    Button(state.isTaggingRecent ? "Tagging…" : "Tag Recent Downloads") {
                        state.tagRecentDownloads(limit: 10)
                    }
                    .disabled(state.isTaggingRecent || !state.isModelReady)

                    Spacer()

                    Text(state.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Section("Upload Button Detector") {
                Toggle("Enable Upload Detector & Floating Shelf", isOn: $state.config.uploadHelperEnabled)
                    .onChange(of: state.config.uploadHelperEnabled) { _, _ in
                        state.saveConfig()
                    }

                Toggle("Auto-filter Open Panel by predicted tag", isOn: $state.config.autoFilterOpenPanel)
                    .onChange(of: state.config.autoFilterOpenPanel) { _, _ in
                        state.saveConfig()
                    }

                HStack {
                    Text("Accessibility Permission")
                    Spacer()
                    if state.isAccessibilityTrusted {
                        Label("Granted", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button("Grant Permission…") {
                            state.requestAccessibilityPermission()
                        }
                    }
                }

                LabeledContent("Last Detection") {
                    Text(state.lastPredictionSummary)
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
            }

            Section("Local Model & App") {
                HStack {
                    Text("LiquidAI d1-2B Model")
                    Spacer()
                    if state.isModelReady {
                        Label("Ready", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else if state.isDownloadingModel {
                        ProgressView(value: state.downloadProgress?.fractionCompleted ?? 0)
                            .frame(width: 140)
                    } else {
                        Button("Download (~1.3 GB)") {
                            state.downloadModel()
                        }
                    }
                }

                Toggle("Start Kondo at Login", isOn: Binding(
                    get: { state.config.launchAtLogin },
                    set: { state.setLaunchAtLogin($0) }
                ))

                Toggle("Show Menu Bar Icon", isOn: $state.config.showMenuBarIcon)
                    .onChange(of: state.config.showMenuBarIcon) { _, newValue in
                        state.saveConfig()
                        onMenuBarVisibilityChanged(newValue)
                    }
            }

            Section("Updates") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Kondo \(state.updateManager.currentVersionDisplay)")
                            .font(.body)
                        if let lastCheck = state.updateManager.lastUpdateCheckDate {
                            Text("Last checked \(lastCheck, style: .relative) ago")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if !state.updateManager.isConfigured {
                            Text("Updates are enabled when running from Kondo.app")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Check for Updates…") {
                        state.updateManager.checkForUpdates()
                    }
                    .disabled(!state.updateManager.canCheckForUpdates)
                }

                Toggle("Automatically check for updates", isOn: Binding(
                    get: { state.updateManager.automaticallyChecksForUpdates },
                    set: { state.updateManager.automaticallyChecksForUpdates = $0 }
                ))
                .disabled(!state.updateManager.isConfigured)

                Toggle("Automatically download and install updates", isOn: Binding(
                    get: { state.updateManager.automaticallyDownloadsUpdates },
                    set: { state.updateManager.automaticallyDownloadsUpdates = $0 }
                ))
                .disabled(!state.updateManager.isConfigured)
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 8)
    }

    private var categoriesTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Enable renaming only for categories with generic filenames (like IMG_4821.jpg or Screenshots). All other files keep their original names.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.top, 12)

            List {
                ForEach($state.config.categories) { $category in
                    HStack(spacing: 12) {
                        Circle()
                            .fill(swiftUIColor(for: category.tagColor))
                            .frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(category.displayName)
                                .font(.body.weight(.medium))
                            Text(category.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        Toggle("Allow Rename", isOn: $category.allowRename)
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .help("Allow renaming generic filenames in \(category.displayName)")
                            .onChange(of: category.allowRename) { _, _ in
                                state.saveConfig()
                            }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private var activityTab: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Recent Tagging & Move History")
                    .font(.headline)
                Spacer()
                Button("Undo Last") {
                    state.undoLastOperation()
                }
                .disabled(state.recentOperations.first(where: { $0.status == "applied" }) == nil)
            }
            .padding(16)

            Divider()

            if state.recentOperations.isEmpty {
                ContentUnavailableView(
                    "No Activity Yet",
                    systemImage: "tray",
                    description: Text("New downloads tagged by Kondo will appear here with 1-click Undo.")
                )
            } else {
                List(state.recentOperations) { op in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(URL(fileURLWithPath: op.destPath).lastPathComponent)
                                .font(.body.weight(.medium))
                                .strikethrough(op.status == "undone")
                            HStack(spacing: 6) {
                                Text(op.appliedTags.joined(separator: ", "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("•")
                                    .foregroundStyle(.tertiary)
                                Text(op.status == "undone" ? "Undone" : "\(Int(op.confidence * 100))% (\(op.source))")
                                    .font(.caption)
                                    .foregroundStyle(op.status == "undone" ? .orange : .secondary)
                            }
                        }
                        Spacer()
                        if op.status == "applied" {
                            Button("Undo") {
                                state.undoOperation(id: op.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func swiftUIColor(for tagColor: TagColor) -> Color {
        switch tagColor {
        case .none: .secondary.opacity(0.35)
        case .gray: .gray
        case .green: .green
        case .purple: .purple
        case .blue: .blue
        case .yellow: .yellow
        case .red: .red
        case .orange: .orange
        }
    }
}
