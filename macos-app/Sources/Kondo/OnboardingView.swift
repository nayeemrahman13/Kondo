import AppKit
import SwiftUI

struct OnboardingView: View {
    @Bindable var state: AppState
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
        case 1: "When a site asks for a résumé, Kondo can narrow the list to résumés. Choose Clear to see all files again. This step is optional."
        default: "Powered by Liquid AI’s d1-2B on-device decision model. Everything runs locally on this Mac—you can also download the model later in Settings."
        }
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
                    Section("Upload helper") { UploadControls(state: state) }
                default:
                    Section { ModelControls(state: state) }
                    Section("Startup") {
                        StartupControls(state: state, onMenuBarVisibilityChanged: { _ in })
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
            .controlSize(.large)
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
        }
        .frame(width: 560, height: 540)
        .background(.background)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state.refreshPermissions()
        }
    }

    private func navigate(to next: Int) {
        let instant = reduceMotion || NSApp.currentEvent?.type == .keyDown
        withAnimation(instant ? nil : .easeOut(duration: 0.16)) { step = next }
    }
}
