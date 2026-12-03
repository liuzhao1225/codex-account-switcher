import AppKit
import SwiftUI
import SwitcherCore
import Testing

@testable import CodexAccountSwitcher

@MainActor
struct AccountSelectionAppearanceTests {
    @Test(arguments: [ColorScheme.light, .dark], [AppLanguage.english, .simplifiedChinese, .italian])
    func selectedRowsHaveAnUnambiguousBorderAndFitTheMenu(scheme: ColorScheme, language: AppLanguage) throws {
        let active = try render(row(active: true, language: language), scheme: scheme)
        let inactive = try render(row(active: false, language: language), scheme: scheme)
        #expect(active.width == 376 && inactive.width == 376)
        #expect(active.height == inactive.height)
        let activeBitmap = NSBitmapImageRep(cgImage: active)
        let inactiveBitmap = NSBitmapImageRep(cgImage: inactive)
        let selectedBorder = try #require(activeBitmap.colorAt(x: 1, y: active.height / 2)?.usingColorSpace(.deviceRGB))
        let normalBorder = try #require(inactiveBitmap.colorAt(x: 1, y: inactive.height / 2)?.usingColorSpace(.deviceRGB))
        let difference = abs(selectedBorder.redComponent - normalBorder.redComponent)
            + abs(selectedBorder.greenComponent - normalBorder.greenComponent)
            + abs(selectedBorder.blueComponent - normalBorder.blueComponent)
        #expect(difference > 0.3)

        if let directory = ProcessInfo.processInfo.environment["SWITCHER_POPOVER_CAPTURE_DIR"] {
            let preview = try render(
                VStack(spacing: 8) {
                    row(active: true, language: language)
                    row(active: false, language: language)
                }.padding(12).background(SwitcherDesign.canvas), scheme: scheme, width: 400)
            let url = URL(fileURLWithPath: directory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try #require(NSBitmapImageRep(cgImage: preview).representation(using: .png, properties: [:]))
                .write(to: url.appending(path: "account-selection-\(language.rawValue)-\(scheme == .dark ? "dark" : "light").png"))
        }
    }

    private func row(active: Bool, language: AppLanguage) -> some View {
        AccountRow(
            account: AccountProfile(id: UUID(), displayName: "Workspace", email: "workspace@example.test",
                accountID: "fixture", createdAt: Date(timeIntervalSince1970: 1_800_000_000)),
            usageState: .loaded(WeeklyUsage(remainingPercent: 94,
                resetsAt: Date(timeIntervalSince1970: 1_800_000_000), fiveHourRemainingPercent: 61,
                fiveHourResetsAt: Date(timeIntervalSince1970: 1_799_900_000))),
            subscription: nil, subscriptionState: .idle, isActive: active,
            language: language, showsFiveHourUsage: true, now: Date(timeIntervalSince1970: 1_799_800_000))
    }

    private func render<Content: View>(_ content: Content, scheme: ColorScheme, width: CGFloat = 376) throws -> CGImage {
        let renderer = ImageRenderer(content: content.frame(width: width)
            .background(SwitcherDesign.canvas).environment(\.colorScheme, scheme))
        renderer.scale = 1
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        var image: CGImage?
        NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            image = renderer.cgImage
        }
        return try #require(image)
    }
}
