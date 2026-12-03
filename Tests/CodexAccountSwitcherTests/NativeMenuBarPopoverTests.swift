import AppKit
import SwiftUI
import Testing

@testable import CodexAccountSwitcher

@MainActor
struct NativeMenuBarPopoverTests {
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func nativeWindowShrinksAfterTallPagesAndFillsItsContent(appearance: NSAppearance.Name) async throws {
        _ = NSApplication.shared
        let anchor = NSWindow(
            contentRect: NSRect(x: 100, y: 500, width: 440, height: 40),
            styleMask: [.borderless], backing: .buffered, defer: false)
        anchor.isReleasedWhenClosed = false
        anchor.backgroundColor = .systemRed
        let button = NSButton(frame: NSRect(x: 200, y: 5, width: 40, height: 30))
        anchor.contentView?.addSubview(button)
        anchor.orderFrontRegardless()
        let state = NativePopoverFixture()
        let content = MenuBarContentPopover(content: NativePopoverFixtureView(state: state))
        content.popover.appearance = NSAppearance(named: appearance)
        content.show(relativeTo: button.bounds, of: button)
        defer {
            content.popover.close()
            anchor.close()
        }
        let nativeWindow = try #require(content.hostingController.view.window)
        for height: CGFloat in [560, 160, 480, 160] {
            state.height = height
            // Exercise the automatic content-size callback, not an explicit test-only resize.
            for _ in 0..<100 {
                content.hostingController.view.layoutSubtreeIfNeeded()
                content.hostingController.view.displayIfNeeded()
                if abs(content.popover.contentSize.height - height) < 1 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            content.hostingController.view.layoutSubtreeIfNeeded()
            #expect(abs(content.popover.contentSize.height - height) < 1)
            #expect(abs(content.hostingController.view.bounds.height - height) < 1)
            #expect(nativeWindow.isOpaque)
            #expect(nativeWindow.backgroundColor.alphaComponent == 1)
            // The native frame may include the arrow/chrome, but must not retain a tall page.
            #expect(nativeWindow.frame.height >= height)
            #expect(nativeWindow.frame.height < height + 80)
        }
        content.popover.performClose(nil)
        #expect(!content.popover.isShown)
        content.show(relativeTo: button.bounds, of: button)
        #expect(content.popover.isShown)
        #expect(abs(content.hostingController.view.bounds.height - 160) < 1)
        #expect(try #require(content.hostingController.view.window).frame.height < 240)
        #expect(try #require(content.hostingController.view.window).isOpaque)
        let view = content.hostingController.view
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        for (x, y) in [
            (2, 2), (bitmap.pixelsWide / 2, bitmap.pixelsHigh / 2),
            (bitmap.pixelsWide - 3, bitmap.pixelsHigh - 3),
        ] {
            #expect(try #require(bitmap.colorAt(x: x, y: y)).alphaComponent > 0.99)
        }
        if let directory = ProcessInfo.processInfo.environment["SWITCHER_POPOVER_CAPTURE_DIR"] {
            let url = URL(fileURLWithPath: directory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: url.appending(path: "native-popover-\(appearance.rawValue).png"))
        }
    }
}

@MainActor
private final class NativePopoverFixture: ObservableObject {
    @Published var height: CGFloat = 560
}

private struct NativePopoverFixtureView: View {
    @ObservedObject var state: NativePopoverFixture
    var body: some View {
        VStack(spacing: 0) {
            Text("切换账号").font(.headline).padding()
            Divider()
            Text("原生弹窗背景与高度验证").padding()
            Spacer(minLength: 0)
            Divider()
            HStack {
                Button("取消") {}
                Spacer()
                Button("切换账号") {}
            }.padding()
        }
        .frame(width: 400, height: state.height)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
