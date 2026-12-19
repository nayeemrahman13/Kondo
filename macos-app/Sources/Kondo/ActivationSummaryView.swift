import AppKit
import KondoCore
import SwiftUI

/// Keyboard shortcut drawn as individual keycaps, e.g. ⌃ ⌥ K.
struct Keycaps: View {
    let shortcut: SearchShortcut

    var body: some View {
        HStack(spacing: 3) {
            ForEach(shortcut.keycaps, id: \.self) { key in
                Text(key)
                    .font(.system(.callout, design: .rounded).weight(.medium))
                    .frame(minWidth: 22, minHeight: 22)
                    .padding(.horizontal, key.count > 1 ? 6 : 0)
                    .background {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(.background)
                            .shadow(color: .black.opacity(0.12), radius: 0, y: 1)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                    }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(shortcut.spokenLabel)
    }
}

/// First-run confirmation shown right after onboarding, so Kondo doesn't seem to vanish once it
/// drops out of the Dock: what is running, where Kondo lives now, and how to search.
struct ActivationSummaryView: View {
    let state: AppState
    let isFloating: Bool
    let onDone: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                KondoIcon(size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Kondo is running")
                        .font(.title3.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("It works quietly in the background.")
                        .foregroundStyle(.secondary)
                }
            }
            .staggered(0, appeared: appeared, reduceMotion: reduceMotion)

            VStack(alignment: .leading, spacing: 14) {
                searchRow.staggered(1, appeared: appeared, reduceMotion: reduceMotion)
                whereRow.staggered(2, appeared: appeared, reduceMotion: reduceMotion)
                organizingRow.staggered(3, appeared: appeared, reduceMotion: reduceMotion)
                if state.config.uploadFilteringEnabled {
                    uploadRow.staggered(4, appeared: appeared, reduceMotion: reduceMotion)
                }
            }

            HStack {
                Spacer()
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            }
        }
        .padding(20)
        .frame(width: 360, alignment: .leading)
        .background {
            if isFloating {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
                    }
            }
        }
        .opacity(isFloating && !appeared ? 0 : 1)
        .scaleEffect(isFloating && !appeared && !reduceMotion ? 0.97 : 1, anchor: .top)
        .background {
            // Escape closes the summary even though no control has keyboard focus.
            Button("Close", action: onDone)
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onAppear {
            withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 1)) {
                appeared = true
            }
        }
        .task { await state.buildReadyNowPreviewIfNeeded() }
        .animation(.easeOut(duration: 0.2), value: state.isAccessibilityTrusted)
        .animation(.easeOut(duration: 0.2), value: state.isModelReady)
        .animation(.easeOut(duration: 0.2), value: state.isDownloadingModel)
        .animation(.easeOut(duration: 0.2), value: state.initialOrganizePhase)
    }

    private var searchRow: some View {
        row("magnifyingglass", "Find any file") {
            if state.search.enabled && state.search.registered {
                HStack(spacing: 8) {
                    Keycaps(shortcut: state.search.shortcut)
                    Text("from any app").foregroundStyle(.secondary)
                }
            } else if state.search.enabled {
                Text("\(state.search.shortcut.displayLabel) is in use by another app. Pick another shortcut in Settings › General.")
            } else {
                Text(isFloating ? "Turn on a search shortcut in Settings › General." : "Choose Find a File… from the Kondo menu.")
            }
        }
    }

    private var whereRow: some View {
        row(isFloating ? "gearshape" : "menubar.rectangle",
            isFloating ? "Open settings" : "Lives in your menu bar") {
            Text(isFloating
                 ? "To change settings later, open Kondo from your Applications folder."
                 : "Click the Kondo icon for search, settings, and updates.")
        }
    }

    private var organizingRow: some View {
        row("arrow.down.circle", "Organizing \(state.config.watchDirectoryURL.lastPathComponent)") {
            if !state.hasDownloadsAccess {
                Label("Kondo can’t read this folder yet. Allow it in System Settings › Privacy & Security › Files & Folders.",
                      systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(StatusLabelStyle(tint: .orange))
            } else if state.isModelReady {
                initialOrganizeDetail
                    .transition(.opacity)
            } else if state.isDownloadingModel {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Getting ready to organize.")
                    SetupProgress(state: state)
                        .controlSize(.small)
                    if state.initialOrganizePhase == .waiting,
                       state.readyNowPreview?.isEmpty != false {
                        // The preview itself proves the wait is productive; the promise
                        // line only appears when there is nothing to show yet.
                        Text("Your newest files get tagged automatically the second setup finishes.")
                    }
                    if let preview = state.readyNowPreview, !preview.isEmpty {
                        ReadyNowPreviewView(preview: preview)
                    }
                }
                .transition(.opacity)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(state.downloadError ?? "Paused until setup finishes.",
                          systemImage: "exclamationmark.triangle.fill")
                        .labelStyle(StatusLabelStyle(tint: .orange))
                    Spacer(minLength: 0)
                    Button("Try Again") { state.installModel() }
                        .controlSize(.small)
                }
                .transition(.opacity)
            }
        }
    }

    /// The first-run payoff: the automatic pass over the newest files, live.
    @ViewBuilder private var initialOrganizeDetail: some View {
        switch state.initialOrganizePhase {
        case .running(let done, let total):
            VStack(alignment: .leading, spacing: 6) {
                Text(state.config.mode.subtitle)
                HStack(spacing: 8) {
                    ProgressView(value: total > 0 ? Double(done) / Double(total) : 0)
                        .frame(width: 130)
                    Text("Tagging your newest files… \(done) of \(total)")
                        .monospacedDigit()
                }
            }
        case .finished(let count) where count > 0:
            VStack(alignment: .leading, spacing: 6) {
                Label("Tagged your \(count) newest \(count == 1 ? "file" : "files").",
                      systemImage: "checkmark.circle.fill")
                    .labelStyle(StatusLabelStyle(tint: .green))
                Button("Show in Finder") {
                    NSWorkspace.shared.open(state.config.watchDirectoryURL)
                }
                .controlSize(.small)
            }
        case .finished:
            // Everything was already tagged: close the promise without a dead checkmark.
            Text("Nothing left to tag — the next file you download gets tagged automatically.")
        default:
            Text(state.config.mode.subtitle)
        }
    }

    private var uploadRow: some View {
        row("arrow.up.doc", "Upload helper") {
            if state.isAccessibilityTrusted {
                Label("Ready in upload dialogs", systemImage: "checkmark.circle.fill")
                    .labelStyle(StatusLabelStyle(tint: .green))
                    .transition(.opacity)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label("Paused until you allow Accessibility access.", systemImage: "exclamationmark.triangle.fill")
                        .labelStyle(StatusLabelStyle(tint: .orange))
                    Spacer(minLength: 0)
                    Button("Allow…") { state.requestAccessibilityPermission() }
                        .controlSize(.small)
                }
                .transition(.opacity)
            }
        }
    }

    private func row(_ symbol: String, _ title: String, @ViewBuilder detail: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(.tint)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                detail()
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

struct StatusLabelStyle: LabelStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            configuration.icon.foregroundStyle(tint)
            configuration.title
        }
    }
}

private extension View {
    /// First-run only: rows settle in one after another. Reduced motion keeps a plain fade.
    func staggered(_ index: Int, appeared: Bool, reduceMotion: Bool) -> some View {
        opacity(appeared ? 1 : 0)
            .offset(y: appeared || reduceMotion ? 0 : 6)
            .animation(
                reduceMotion
                    ? .easeOut(duration: 0.15)
                    : .spring(response: 0.35, dampingFraction: 1).delay(0.05 * Double(index)),
                value: appeared
            )
    }
}
