import SwitcherCore
import AppKit
import SwiftUI

struct MenuBarPopover: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updater: AppUpdater
    @ViewState private var page: PopoverPage = .accounts
    @ViewState private var accountListMaxHeight = Self.accountListMaxHeight(on: NSScreen.main)

    var body: some View {
        VStack(spacing: 0) {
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
                case let .confirmSwitch(account):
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
        }
        .frame(width: 400)
        .onAppear {
            page = model.isAddingAccount ? .manageAccounts : .accounts
            accountListMaxHeight = Self.accountListMaxHeight(
                on: NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            )
        }
        .task {
            await model.start()
            model.refreshWeeklyUsage()
            await model.refreshCodexActivity()
        }
    }

    private var accountPage: some View {
        VStack(spacing: 0) {
            if !model.activeIdentityConfirmed {
                HStack(spacing: 8) {
                    Text(model.text("active_unconfirmed"))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button(model.text("manage")) {
                        page = .manageAccounts
                    }
                    .fixedSize()
                    .disabled(model.isMutating || updater.isInstalling)
                }
                .font(.caption)
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(.orange.opacity(0.08))
            }

            if model.pendingAppServerRestart || (model.activeCodexSessions ?? 0) > 0 {
                VStack(alignment: .leading, spacing: 2) {
                    if let sessions = model.activeCodexSessions, sessions > 0 {
                        Text(model.format("codex_busy_indicator", String(sessions)))
                    }
                    if model.pendingAppServerRestart {
                        Text(model.text("codex_restart_pending"))
                    }
                }
                .font(.caption)
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }

            if model.accounts.isEmpty {
                Text(model.text("no_accounts"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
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
                    .disabled(model.isMutating || model.isAddingAccount)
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
                .disabled(model.isMutating || updater.isInstalling)

                FooterAction(
                    title: model.text("settings"),
                    systemImage: "gearshape"
                ) {
                    page = .settings
                }
                .disabled(model.isMutating)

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

    private static func accountListMaxHeight(on screen: NSScreen?) -> CGFloat? {
        // Leave space for the footer, update banner, and status messages.
        screen.map { $0.visibleFrame.height * 0.75 }
    }

    private func accountList(_ accounts: [AccountProfile], now: Date) -> some View {
        VStack(spacing: 8) {
            ForEach(accounts) { account in
                Button {
                    if account.id == model.activeAccountID {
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
                        isActive: account.id == model.activeAccountID,
                        language: model.settings.language,
                        showsFiveHourUsage: model.settings.showsFiveHourUsage,
                        now: now
                    )
                }
                .buttonStyle(.plain)
                .disabled(model.isMutating || updater.isInstalling)
            }
        }
        .padding(8)
    }
}

private enum PopoverPage {
    case accounts
    case manageAccounts
    case settings
    case confirmSwitch(AccountProfile)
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
                Text(model.text(model.settings.reopensDesktopAfterSwitch ? "switch_body" : "switch_body_no_reopen"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                let warningKeys = CodexActivity.switchWarningKeys(
                    sessions: model.activeCodexSessions,
                    restartsAppServer: model.settings.restartsAppServerDaemonAfterSwitch
                )
                if !warningKeys.isEmpty {
                    Text(warningKeys.map { model.format($0, String(model.activeCodexSessions ?? 0)) }.joined(separator: " "))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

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
        .task { await model.refreshCodexActivity() }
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
            .buttonStyle(.plain)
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
                .frame(maxWidth: .infinity, minHeight: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcut)
        .frame(maxWidth: .infinity)
        .background(
            Color.primary.opacity(isHovering ? 0.06 : 0),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .onHover { isHovering = $0 }
    }
}
