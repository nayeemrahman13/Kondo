import AppKit
import SwiftUI

struct FilterIndicatorView: View {
    let label: String
    let onClear: () -> Void
    let onHoverChanged: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var isClearHovered = false

    var body: some View {
        HStack(spacing: 8) {
            KondoIcon(size: 18)

            (
                Text("Showing ")
                    .foregroundStyle(.secondary)
                + Text(label)
                    .foregroundStyle(.primary)
                    .fontWeight(.semibold)
            )
            .font(.callout)
            .lineLimit(1)

            Rectangle()
                .fill(Color.primary.opacity(0.16))
                .frame(width: 1, height: 12)

            Button(action: onClear) {
                Text("Clear")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(isClearHovered ? .primary : .secondary)
                    .padding(.horizontal, 7)
                    .frame(minHeight: 24)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isClearHovered ? Color.primary.opacity(0.09) : Color.clear)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Clear filter and show all files")
            .onHover { hovering in
                isClearHovered = hovering
            }
            .help("Show all files")
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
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
}
