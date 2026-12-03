import AppKit
import Combine
import SwiftUI

/// Own the native popover rather than relying on MenuBarExtra's cached window size.
@MainActor
final class MenuBarController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let label: StatusItemHostingView<MenuBarStatusLabel>
    private let content: MenuBarContentPopover<MenuBarPopover>
    private var observations: Set<AnyCancellable> = []

    init(model: AppModel, updater: AppUpdater) {
        label = StatusItemHostingView(rootView: MenuBarStatusLabel(model: model, updater: updater))
        content = MenuBarContentPopover(content: MenuBarPopover(model: model, updater: updater))
        super.init()
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(togglePopover)
        label.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        ])
        resizeStatusItem()
        Publishers.Merge(model.objectWillChange, updater.objectWillChange)
            .sink { [weak self] _ in
                // objectWillChange fires before the published value is installed.
                DispatchQueue.main.async { self?.resizeStatusItem() }
            }
            .store(in: &observations)
    }

    private func resizeStatusItem() {
        statusItem.length = max(28, ceil(label.fittingSize.width) + 12)
    }

    @objc private func togglePopover() {
        if content.popover.isShown {
            content.popover.performClose(nil)
        } else if let button = statusItem.button {
            content.show(relativeTo: button.bounds, of: button)
        }
    }
}

private final class StatusItemHostingView<Content: View>: NSHostingView<Content> {
    // Let NSStatusBarButton own clicks even when they land on the SwiftUI label.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class MenuBarContentPopover<Content: View>: NSObject, NSPopoverDelegate {
    let popover = NSPopover()
    let hostingController = PopoverHostingController(rootView: AnyView(EmptyView()))
    private let width: CGFloat = SwitcherDesign.width

    init(content: Content) {
        super.init()
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        hostingController.sizingOptions = [.preferredContentSize]
        hostingController.onSizeChange = { [weak self] size in self?.applyContentSize(size) }
        hostingController.rootView = AnyView(content.frame(width: width).fixedSize(horizontal: false, vertical: true))
        popover.contentViewController = hostingController
        resizeToFit()
    }

    func show(relativeTo rect: NSRect, of view: NSView) {
        resizeToFit()
        popover.show(relativeTo: rect, of: view, preferredEdge: .minY)
        configureSurface()
    }

    func resizeToFit() {
        let size = hostingController.sizeThatFits(in: NSSize(width: width, height: .greatestFiniteMagnitude))
        applyContentSize(size)
    }

    private func applyContentSize(_ size: CGSize) {
        guard size.height.isFinite, size.height > 0 else { return }
        let desired = NSSize(width: width, height: ceil(size.height))
        if popover.contentSize != desired { popover.contentSize = desired }
        configureSurface()
    }

    func popoverDidShow(_ notification: Notification) { resizeToFit() }

    private func configureSurface() {
        // Fill the native surface too: an opaque SwiftUI child cannot cover unused host bounds.
        hostingController.view.window?.backgroundColor = .windowBackgroundColor
        hostingController.view.window?.isOpaque = true
    }
}

@MainActor
final class PopoverHostingController<Content: View>: NSHostingController<Content> {
    var onSizeChange: ((NSSize) -> Void)?
    override var preferredContentSize: NSSize {
        didSet { onSizeChange?(preferredContentSize) }
    }
}
