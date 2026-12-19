import AppKit
import SwiftUI

struct OnboardingView: View {
    @Bindable var state: AppState
    let onMenuBarVisibilityChanged: (Bool) -> Void
    let onFinish: () -> Void

    @State private var step = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var title: String {
        switch step {
        case 0: "Welcome to Kondo"
        case 1: "Find the right file faster"
        default: "Set up this Mac"
        }
    }

    private var subtitle: String {
        switch step {
        case 0: "Choose how Kondo organizes new downloads. With Finder Tags, your files stay where they are."
        case 1: "When a site asks for a résumé, Kondo narrows the upload dialog to your résumés. Choose Clear to see all files again."
        default: "Kondo organizes your downloads right on this Mac, so your files never leave it."
        }
    }

    /// On the upload step, skipping past a missing permission is allowed but never the default.
    private var isSkippingAccessibility: Bool {
        step == 1 && state.uploadHelperNeedsAccessibility
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                if step == 0 {
                    KondoIcon(size: 64)
                } else {
                    Image(systemName: step == 1 ? "doc.text.magnifyingglass" : "laptopcomputer")
                        .font(.system(size: 44, weight: .medium))
                        .foregroundStyle(.tint)
                        .frame(height: 64)
                        .accessibilityHidden(true)
                }
                Text(title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                Text(subtitle)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 22)
            .frame(maxWidth: .infinity)
            .background {
                LinearGradient(colors: [.blue.opacity(0.14), .orange.opacity(0.06), .clear],
                               startPoint: .top, endPoint: .bottom)
            }
            .id(step)

            Form {
                switch step {
                case 0:
                    Section { FolderAccess(state: state) }
                    Section { OrganizationControls(state: state) }
                case 1:
                    Section("Upload helper") {
                        UploadControls(state: state, permissionIsDefaultAction: true)
                    }
                default:
                    Section {
                        OrganizingSetupControls(state: state)
                        if state.isDownloadingModel, let preview = state.readyNowPreview, !preview.isEmpty {
                            ReadyNowPreviewView(preview: preview)
                        }
                    } footer: {
                        Group {
                            if state.isDownloadingModel {
                                Text("Setup continues in the background. You can start Kondo now, and organizing begins when it’s done.")
                            } else if !state.isModelReady {
                                Text("You can start Kondo and search now. Organizing begins when setup finishes.")
                            }
                        }
                        .formFooterStyle()
                    }
                    Section("Startup") {
                        StartupControls(state: state, onMenuBarVisibilityChanged: onMenuBarVisibilityChanged)
                    }
                    if state.search.enabled {
                        Section("Find files") {
                            LabeledContent {
                                Keycaps(shortcut: state.search.shortcut)
                            } label: {
                                Text("Search from any app")
                                Text("Press this shortcut to find a file — it already works. You can change it in Settings.")
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .toggleStyle(.switch)
            .id(step)

            Divider()
            HStack(spacing: 12) {
                Text("Step \(step + 1) of 3")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                if step > 0 {
                    Button("Back") { navigate(to: step - 1) }
                }
                if isSkippingAccessibility {
                    Button("Continue Without Access") { navigate(to: step + 1) }
                        .help("The upload helper stays paused until you allow Accessibility access.")
                } else {
                    Button(step == 2 ? "Start Kondo" : "Continue") {
                        if step < 2 {
                            navigate(to: step + 1)
                        } else {
                            state.completeOnboarding()
                            onFinish()
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
            }
            .controlSize(.large)
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
        }
        .frame(width: 560, height: 580)
        .background(.background)
        .task { await state.watchPermissions() }
        .task { await state.buildReadyNowPreviewIfNeeded() }
        .onChange(of: state.isAccessibilityTrusted) { wasTrusted, isTrusted in
            // The switch was just flipped in System Settings: bring the user back to see it confirmed.
            guard !wasTrusted, isTrusted, !NSApp.isActive else { return }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func navigate(to next: Int) {
        let instant = reduceMotion || NSApp.currentEvent?.type == .keyDown
        withAnimation(instant ? nil : .easeOut(duration: 0.16)) { step = next }
    }
}
