import AppKit
import SwiftUI

/// Shared presentation tokens. Native semantic colors preserve contrast in both appearances.
enum SwitcherDesign {
    static let width: CGFloat = 400
    static let inset: CGFloat = 16
    static let radius: CGFloat = 10
    static let canvas = Color(nsColor: .windowBackgroundColor)
    static let surface = Color(nsColor: .controlBackgroundColor)
    static let border = Color.primary.opacity(0.08)
    static let accent = Color(
        nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 0.57, green: 0.73, blue: 0.72, alpha: 1)
                : NSColor(srgbRed: 0.19, green: 0.39, blue: 0.38, alpha: 1)
        })
    static let title = Font.system(size: 15, weight: .semibold)
    static let body = Font.system(size: 12)
    static let caption = Font.system(size: 11)

    static func motion(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.16)
    }
}

struct SurfaceCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(SwitcherDesign.surface, in: RoundedRectangle(cornerRadius: SwitcherDesign.radius))
            .overlay {
                RoundedRectangle(cornerRadius: SwitcherDesign.radius)
                    .strokeBorder(SwitcherDesign.border, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

struct QuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
            .background(
                Color.primary.opacity(
                    isEnabled ? (configuration.isPressed ? 0.11 : hovering ? 0.06 : 0) : 0),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7))
            .onHover { hovering = $0 }
            .animation(SwitcherDesign.motion(reduceMotion: reduceMotion), value: hovering)
            .animation(SwitcherDesign.motion(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

struct FormField<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            content()
                .controlSize(.large)
        }
    }
}

struct StatusNotice: View {
    let text: String
    var symbol = "arrow.triangle.branch"

    var body: some View {
        Label(text, systemImage: symbol)
            .font(SwitcherDesign.caption)
            .foregroundStyle(SwitcherDesign.accent)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(SwitcherDesign.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, SwitcherDesign.inset)
            .padding(.vertical, 8)
    }
}
