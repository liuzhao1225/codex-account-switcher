import AppKit
import SwiftUI
import SwitcherCore

struct MenuBarPopover: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updater: AppUpdater
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var page: PopoverPage = .accounts
    @ViewState private var accountListMaxHeight = Self.accountListMaxHeight(on: NSScreen.main)

    var body: some View {
        VStack(spacing: 0) {
            if let notice = model.recoveryNotice {
                StatusNotice(text: notice, symbol: "checkmark.shield")
            }
            if let error = model.visibleError {
                InlineErrorBanner(
                    title: model.text(error.titleKey),
                    message: error.messageKey.map(model.text) ?? error.message,
                    dismissTitle: model.text("ok"),
                    onDismiss: model.dismissError
                )
                Divider()
            }

            Group {
                switch page {
                case .accounts:
                    accountPage
                case .manageAccounts:
                    ManageAccountsView(model: model) {
                        page = .accounts
                    }
                    .disabled(updater.isInstalling)
                case .settings:
                    SettingsView(model: model, updater: updater) {
                        page = .accounts
                    }
                case .confirmSwitch(let account):
                    SwitchConfirmationPage(
                        model: model,
                        account: account,
                        onCancel: {
                            page = .accounts
                        },
                        onConfirm: {
                            page = .accounts
                            Task { await model.switchAccount(to: account.id) }
                        }
                    )
                    .disabled(updater.isInstalling)
                }
            }
            .id(page.animationKey)
            .transition(.opacity)
        }
        .frame(width: SwitcherDesign.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(SwitcherDesign.canvas)
        .tint(SwitcherDesign.accent)
        .accentColor(SwitcherDesign.accent)
        .font(SwitcherDesign.body)
        .buttonStyle(.bordered)
        .animation(SwitcherDesign.motion(reduceMotion: reduceMotion), value: page.animationKey)
        .onAppear {
            page = model.isAddingAccount ? .manageAccounts : .accounts
            accountListMaxHeight = Self.accountListMaxHeight(
                on: NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            )
        }
        .task {
            await model.start()
            model.refreshWeeklyUsage()
        }
    }

    private var accountPage: some View {
        VStack(spacing: 0) {
            accountHeader
            if let target = model.routingTarget {
                StatusNotice(text: model.format("routing_active", target.preferredTitle))
            }
            if !model.activeIdentityConfirmed && model.routingTarget == nil {
                HStack(spacing: 8) {
                    Text(model.text("active_unconfirmed"))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button(model.text("manage")) {
                        page = .manageAccounts
                    }
                    .fixedSize()
                    .disabled((model.isMutating || model.isRoutingBusy) || updater.isInstalling)
                }
                .font(.caption)
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(.orange.opacity(0.08))
            }

            if model.accounts.isEmpty {
                Label(model.text("no_accounts"), systemImage: "person.crop.circle.badge.plus")
                    .font(SwitcherDesign.body)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    CappedScrollList(
                        items: model.accounts,
                        limit: model.settings.popoverAccountRows.rawValue,
                        maxHeight: accountListMaxHeight
                    ) { items in
                        accountList(items, now: context.date)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let version = updater.availableVersion {
                Divider()
                HStack(spacing: 8) {
                    Circle().fill(.blue).frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(model.format("update_available", version))
                        .font(.system(size: 11.5, weight: .medium))
                    Spacer(minLength: 4)
                    Button(model.text(updater.isInstalling ? "update_installing" : "update_action")) {
                        updater.checkForUpdates()
                    }
                    .buttonStyle(.link)
                    .disabled(
                        (model.isMutating || model.isRoutingBusy) || model.isAddingAccount
                            || updater.isInstalling)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }

            Divider()
            HStack(spacing: 2) {
                FooterAction(
                    title: model.text("manage"),
                    systemImage: "person.2"
                ) {
                    page = .manageAccounts
                }
                .disabled((model.isMutating || model.isRoutingBusy) || updater.isInstalling)

                FooterAction(
                    title: model.text("settings"),
                    systemImage: "gearshape"
                ) {
                    page = .settings
                }
                .disabled((model.isMutating || model.isRoutingBusy))

                FooterAction(
                    title: model.text("quit"),
                    systemImage: "power",
                    shortcut: KeyboardShortcut("q", modifiers: .command)
                ) {
                    NSApp.terminate(nil)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
        }
    }

    private var accountHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.2.crop.square.stack")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(SwitcherDesign.accent)
                .frame(width: 36, height: 36)
                .background(SwitcherDesign.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                Text("Account Switcher").font(SwitcherDesign.title)
                Text("Codex").font(SwitcherDesign.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(model.accounts.count.formatted())
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.primary.opacity(0.05), in: Capsule())
                .accessibilityLabel(model.text("accounts") + ": " + model.accounts.count.formatted())
        }
        .padding(SwitcherDesign.inset)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
    }

    private static func accountListMaxHeight(on screen: NSScreen?) -> CGFloat? {
        // Leave space for the footer, update banner, and status messages.
        screen.map { $0.visibleFrame.height * 0.75 }
    }

    private func accountList(_ accounts: [AccountProfile], now: Date) -> some View {
        VStack(spacing: 6) {
            ForEach(accounts) { account in
                Button {
                    if account.id == model.displayedActiveAccountID {
                        NSApp.keyWindow?.close()
                    } else {
                        page = .confirmSwitch(account)
                    }
                } label: {
                    AccountRow(
                        account: account,
                        usageState: model.usageStates[account.id] ?? .idle,
                        subscription: model.subscriptionSnapshots[account.id],
                        subscriptionState: model.subscriptionStates[account.id] ?? .idle,
                        isActive: account.id == model.displayedActiveAccountID,
                        language: model.settings.language,
                        showsFiveHourUsage: model.settings.showsFiveHourUsage,
                        now: now
                    )
                }
                .buttonStyle(QuietButtonStyle())
                .disabled((model.isMutating || model.isRoutingBusy) || updater.isInstalling)
            }
        }
        .padding(12)
    }
}

private enum PopoverPage {
    case accounts
    case manageAccounts
    case settings
    case confirmSwitch(AccountProfile)

    var animationKey: Int {
        switch self {
        case .accounts: 0
        case .manageAccounts: 1
        case .settings: 2
        case .confirmSwitch: 3
        }
    }
}

private struct SwitchConfirmationPage: View {
    @ObservedObject var model: AppModel
    let account: AccountProfile
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            PopoverHeader(
                title: model.format("switch_title", account.confirmationTitle),
                backTitle: model.text("cancel"),
                onBack: onCancel
            )

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                if let email = account.labeledEmail {
                    Text(verbatim: email)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Text(
                    model.text(
                        account.isManualConfiguration
                            ? (model.routingTarget == nil ? "routing_enable_body" : "routing_hot_switch_body") : "switch_body")
                )
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 7) {
                    Button(model.text("cancel"), action: onCancel)
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)

                    Button(model.text("switch"), action: onConfirm)
                        .buttonStyle(.borderedProminent)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(14)
        }
    }
}

private struct InlineErrorBanner: View {
    let title: String
    let message: String
    let dismissTitle: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(message)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(QuietButtonStyle())
            .accessibilityLabel(dismissTitle)
            .help(dismissTitle)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.08))
    }
}

private struct FooterAction: View {
    let title: String
    let systemImage: String
    var shortcut: KeyboardShortcut?
    let action: () -> Void

    @ViewState private var isHovering = false

    init(
        title: String,
        systemImage: String,
        shortcut: KeyboardShortcut? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.shortcut = shortcut
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.80)
                .padding(.horizontal, 5)
                .frame(maxWidth: .infinity, minHeight: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(QuietButtonStyle())
        .keyboardShortcut(shortcut)
        .frame(maxWidth: .infinity)
        .background(
            Color.primary.opacity(isHovering ? 0.06 : 0),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .onHover { isHovering = $0 }
    }
}
