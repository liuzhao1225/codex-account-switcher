import SwiftUI
import SwitcherCore

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updater: AppUpdater
    let onBack: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            PopoverHeader(
                title: model.text("settings"),
                backTitle: model.text("back"),
                onBack: onBack
            )
            Divider()

            ScrollView {
                VStack(spacing: 0) {
                    sectionLabel("settings_general")
                    VStack(spacing: 0) {
                        settingRow("launch_at_login") {
                            settingSwitch(
                                "launch_at_login",
                                isOn: Binding(
                                    get: { model.launchesAtLogin },
                                    set: { model.setLaunchAtLogin($0) }
                                ))
                        }
                        if model.launchAtLoginRequiresApproval || model.launchAtLoginUnavailable {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(
                                    model.text(
                                        model.launchAtLoginRequiresApproval
                                            ? "launch_at_login_requires_approval" : "launch_at_login_unavailable")
                                )
                                .foregroundStyle(.orange)
                                if model.launchAtLoginRequiresApproval {
                                    Button(model.text("open_system_settings")) { model.openLoginItemsSettings() }
                                        .buttonStyle(.link)
                                }
                            }
                            .modifier(SettingsDetail())
                        }
                        rowDivider
                        settingRow("show_menu_bar_percentage") {
                            settingSwitch(
                                "show_menu_bar_percentage",
                                isOn: Binding(
                                    get: { model.settings.showsMenuBarPercentage },
                                    set: { enabled in Task { await model.setShowsMenuBarPercentage(enabled) } }
                                ))
                        }
                        rowDivider
                        settingRow("status_bar_usage_window") {
                            Picker(
                                model.text("status_bar_usage_window"),
                                selection: Binding(
                                    get: { model.settings.statusBarUsageWindow },
                                    set: { window in Task { await model.setStatusBarUsageWindow(window) } }
                                )
                            ) {
                                Text(model.text("five_hour")).tag(StatusBarUsageWindow.fiveHour)
                                Text(model.text("weekly")).tag(StatusBarUsageWindow.weekly)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .fixedSize()
                        }
                        rowDivider
                        settingRow("show_five_hour_usage") {
                            settingSwitch(
                                "show_five_hour_usage",
                                isOn: Binding(
                                    get: { model.settings.showsFiveHourUsage },
                                    set: { enabled in Task { await model.setShowsFiveHourUsage(enabled) } }
                                ))
                        }
                        rowDivider
                        settingRow("popover_account_rows") {
                            Picker(
                                model.text("popover_account_rows"),
                                selection: Binding(
                                    get: { model.settings.popoverAccountRows },
                                    set: { rows in Task { await model.setPopoverAccountRows(rows) } }
                                )
                            ) {
                                ForEach(PopoverAccountRows.allCases, id: \.self) { rows in
                                    Text(rows.rawValue.formatted()).tag(rows)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .fixedSize()
                        }
                        rowDivider
                        settingRow("language") {
                            Picker(
                                model.text("language"),
                                selection: Binding(
                                    get: { model.settings.language },
                                    set: { language in Task { await model.setLanguage(language) } }
                                )
                            ) {
                                Text(model.text("system_default")).tag(AppLanguage.system)
                                Text(model.text("english")).tag(AppLanguage.english)
                                Text(model.text("simplified_chinese")).tag(AppLanguage.simplifiedChinese)
                                Text(model.text("italian")).tag(AppLanguage.italian)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .fixedSize()
                        }

                    }
                    .modifier(SurfaceCard())
                    .padding(.horizontal, 12)

                    sectionLabel("settings_automation")
                    VStack(spacing: 0) {
                        settingRow("auto_reset") {
                            settingSwitch(
                                "auto_reset",
                                isOn: Binding(
                                    get: { model.settings.autoResetEnabled },
                                    set: { enabled in Task { await model.setAutoResetEnabled(enabled) } }
                                ))
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(model.text("auto_reset_hint"))
                                .foregroundStyle(.secondary)
                            Button(model.text("open_reset_log")) { model.revealResetExpiryLog() }
                                .buttonStyle(.link)
                        }
                        .modifier(SettingsDetail())

                        rowDivider
                        settingRow("low_usage_reminder") {
                            Picker(
                                model.text("low_usage_reminder"),
                                selection: Binding(
                                    get: { model.settings.lowUsageThreshold },
                                    set: { threshold in Task { await model.chooseLowUsageThreshold(threshold) } }
                                )
                            ) {
                                Text(model.text("low_usage_off")).tag(nil as Int?)
                                ForEach(AppSettings.lowUsageThresholdRange, id: \.self) { percent in
                                    Text("\(percent)%").tag(Optional(percent))
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .fixedSize()
                        }

                    }
                    .modifier(SurfaceCard())
                    .padding(.horizontal, 12)

                    sectionLabel("settings_updates")
                    VStack(spacing: 0) {
                        settingRow("automatically_check_updates") {
                            settingSwitch(
                                "automatically_check_updates",
                                isOn: Binding(
                                    get: { updater.automaticallyChecks },
                                    set: { updater.setAutomaticallyChecks($0) }
                                ))
                        }
                        Text(model.text("update_check_hint"))
                            .foregroundStyle(.secondary)
                            .modifier(SettingsDetail())
                        rowDivider
                        HStack(spacing: 12) {
                            Text(model.format("current_version", updater.currentVersion))
                                .monospacedDigit()
                            Spacer(minLength: 8)
                            Button(model.text("check_for_updates")) { updater.checkForUpdates() }
                                .buttonStyle(.bordered)
                                .fixedSize()
                                .disabled(
                                    (!updater.canCheckForUpdates && updater.availableVersion == nil)
                                        || updater.isInstalling || model.isMutating || model.isAddingAccount)
                        }
                        .modifier(SettingsRowLayout())
                        if let error = updater.lastError {
                            Text(model.text("update_check_failed") + " " + error)
                                .foregroundStyle(.orange)
                                .modifier(SettingsDetail())
                        }
                    }
                    .modifier(SurfaceCard())
                    .padding(.horizontal, 12)
                }
                .padding(.bottom, 12)
            }
            .frame(height: 550)
        }
        .background(SwitcherDesign.canvas)
        .tint(SwitcherDesign.accent)
        .accentColor(SwitcherDesign.accent)
        .font(SwitcherDesign.body)
        .controlSize(.small)
        .onAppear { model.refreshLaunchAtLoginStatus() }
    }

    private var rowDivider: some View {
        Divider().padding(.horizontal, SwitcherDesign.inset)
    }

    private func sectionLabel(_ key: String) -> some View {
        Text(model.text(key))
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, SwitcherDesign.inset)
            .padding(.top, 20)
            .padding(.bottom, 8)
    }

    private func settingRow<Control: View>(
        _ key: String, @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 12) {
            Text(model.text(key))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            control()
        }
        .modifier(SettingsRowLayout())
    }

    private func settingSwitch(_ key: String, isOn: Binding<Bool>) -> some View {
        Toggle(model.text(key), isOn: isOn)
            .labelsHidden()
            .toggleStyle(.switch)
            .fixedSize()
    }
}

private struct SettingsRowLayout: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, SwitcherDesign.inset)
            .padding(.vertical, 8)
            .frame(minHeight: 42)
    }
}

private struct SettingsDetail: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.system(size: 11))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, SwitcherDesign.inset)
            .padding(.bottom, 10)
    }
}
