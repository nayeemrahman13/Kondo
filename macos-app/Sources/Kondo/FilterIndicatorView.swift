import AppKit
import SwiftUI

struct FilterIndicatorView: View {
    let label: String
    let onClear: () -> Void
    let onHoverChanged: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var isClearHovered = false
    @State private var isClearPressed = false

    var body: some View {
        HStack(spacing: 8) {
            kondoIcon

            (
                Text("Showing ")
                    .foregroundStyle(.secondary)
                + Text(label)
                    .foregroundStyle(.primary)
                    .fontWeight(.semibold)
            )
            .font(.system(size: 12.5))
            .tracking(-0.1)
            .lineLimit(1)

            Rectangle()
                .fill(Color.primary.opacity(0.16))
                .frame(width: 1, height: 12)

            Button(action: onClear) {
                Text("Clear")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isClearHovered ? .primary : .secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isClearHovered ? Color.primary.opacity(0.09) : Color.clear)
                    )
            }
            .buttonStyle(IndicatorPressButtonStyle(isPressed: $isClearPressed))
            .scaleEffect(isClearPressed ? 0.96 : 1.0)
            .animation(.easeOut(duration: 0.12), value: isClearPressed)
            .onHover { hovering in
                isClearHovered = hovering
            }
            .help("Show all files")
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .fixedSize()
        .background(.regularMaterial, in: Capsule(style: .continuous))
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.32),
                            Color.primary.opacity(0.12),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
        }
        .opacity(appeared ? 1 : 0)
        .scaleEffect(appeared || reduceMotion ? 1 : 0.95, anchor: .bottom)
        .offset(y: appeared || reduceMotion ? 0 : 5)
        .onHover { hovering in
            onHoverChanged(hovering)
        }
        .onAppear {
            if reduceMotion {
                withAnimation(.easeOut(duration: 0.14)) {
                    appeared = true
                }
            } else {
                withAnimation(.spring(response: 0.22, dampingFraction: 1.0)) {
                    appeared = true
                }
            }
        }
    }

    @ViewBuilder
    private var kondoIcon: some View {
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
           let iconImage = NSImage(contentsOf: iconURL) {
            Image(nsImage: iconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 16, height: 16)
        } else if let appIcon = NSApp.applicationIconImage {
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .frame(width: 16, height: 16)
        } else {
            Image(systemName: "sun.horizon.fill")
                .font(.system(size: 12))
                .foregroundStyle(.tint)
        }
    }
}

private struct IndicatorPressButtonStyle: ButtonStyle {
    @Binding var isPressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, newValue in
                isPressed = newValue
            }
    }
}
