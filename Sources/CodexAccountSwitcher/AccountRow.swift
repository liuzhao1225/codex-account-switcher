import SwitcherCore
import SwiftUI

@MainActor
struct AccountRow: View, @preconcurrency Equatable {
    private final class Formatters {
        let isoDay: DateFormatter
        let subscriptionTime: DateFormatter
        let resetWithDate: DateFormatter
        let resetTimeOnly: DateFormatter

        init(locale: Locale) {
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.timeZone = .autoupdatingCurrent

            isoDay = DateFormatter()
            isoDay.locale = Locale(identifier: "en_US_POSIX")
            isoDay.calendar = gregorian
            isoDay.timeZone = .autoupdatingCurrent
            isoDay.dateFormat = "yyyy-MM-dd"

            subscriptionTime = DateFormatter()
            subscriptionTime.locale = locale
            subscriptionTime.timeZone = .autoupdatingCurrent
            subscriptionTime.setLocalizedDateFormatFromTemplate("yMMMdjmm")

            resetWithDate = DateFormatter()
            resetWithDate.locale = locale
            resetWithDate.timeZone = .autoupdatingCurrent
            resetWithDate.setLocalizedDateFormatFromTemplate("MMMdjmm")

            resetTimeOnly = DateFormatter()
            resetTimeOnly.locale = locale
            resetTimeOnly.timeZone = .autoupdatingCurrent
            resetTimeOnly.setLocalizedDateFormatFromTemplate("jmm")
        }
    }

    private static var formatterCache: [String: Formatters] = [:]
    private static var installedCacheInvalidation = false

    private static func installCacheInvalidationIfNeeded() {
        guard !installedCacheInvalidation else { return }
        installedCacheInvalidation = true
        for name in [NSLocale.currentLocaleDidChangeNotification, Notification.Name.NSSystemTimeZoneDidChange] {
            _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    formatterCache.removeAll()
                }
            }
        }
    }

    private static func formatters(for language: AppLanguage) -> Formatters {
        installCacheInvalidationIfNeeded()
        let locale: Locale
        let key: String
        switch language {
        case .simplifiedChinese:
            key = "zh_CN"
            locale = Locale(identifier: key)
        case .english:
            key = "en_US"
            locale = Locale(identifier: key)
        case .italian:
            key = "it_IT"
            locale = Locale(identifier: key)
        case .system:
            switch L10n.resolvedSystemLanguage {
            case .simplifiedChinese:
                key = "zh_CN"
                locale = Locale(identifier: key)
            case .italian:
                key = "it_IT"
                locale = Locale(identifier: key)
            case .english, .system:
                locale = .autoupdatingCurrent
                key = "sys:\(locale.identifier)"
            }
        }
        if let cached = formatterCache[key] { return cached }
        let created = Formatters(locale: locale)
        formatterCache[key] = created
        return created
    }

    let account: AccountProfile
    let usageState: UsageViewState
    let subscription: SubscriptionSnapshot?
    let subscriptionState: LiveSubscriptionState
    let isActive: Bool
    let language: AppLanguage
    let showsFiveHourUsage: Bool
    /// The saved login fell back to another workspace; it must be chosen again in Codex.
    var workspaceReverted = false
    var now: Date = Date()

    static func == (lhs: AccountRow, rhs: AccountRow) -> Bool {
        guard lhs.account == rhs.account,
              lhs.usageState == rhs.usageState,
              lhs.subscription == rhs.subscription,
              lhs.subscriptionState == rhs.subscriptionState,
              lhs.isActive == rhs.isActive,
              lhs.language == rhs.language,
              lhs.showsFiveHourUsage == rhs.showsFiveHourUsage,
              lhs.workspaceReverted == rhs.workspaceReverted
        else {
            return false
        }
        // `now` only affects whether a Codex live subscription has crossed its staleness deadline.
        guard lhs.account.provider == .codex else { return true }
        let presentation = SubscriptionPresentation(state: lhs.subscriptionState, historical: lhs.subscription)
        return presentation.needsUpdate(at: lhs.now) == presentation.needsUpdate(at: rhs.now)
    }

    var body: some View {
        let fmt = Self.formatters(for: language)
        let title = account.preferredTitle
        HStack(alignment: .center, spacing: 10) {
            Text(account.initials)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .frame(width: 30, height: 30)
                .background(Color.primary.opacity(0.10), in: Circle())

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(verbatim: title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(title)
                    Spacer(minLength: 4)
                    if let usage = usageState.displayedUsage,
                       !showsFiveHourUsage,
                       !(account.provider == .antigravity && !(usage.secondaryGroups?.isEmpty ?? true)),
                       let resetsAt = usage.resetsAt {
                        Text(resetText(for: resetsAt, includesDate: true, formatters: fmt))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    } else if let message = usageState.refreshError {
                        warningIcon(message)
                    }
                }

                if let email = account.labeledEmail {
                    Text(verbatim: email)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(email)
                }

                usageContent(formatters: fmt)
                if account.provider == .codex {
                    if let balance = usageState.displayedUsage?.codexCreditBalance {
                        let label = "\(text("codex_credits")): \(balance)"
                        Text(verbatim: label)
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(label)
                    }

                    let presentation = SubscriptionPresentation(state: subscriptionState, historical: subscription)
                    let subscriptionDetail = presentation.detailText(
                        at: now,
                        language: language,
                        formatDay: fmt.isoDay.string(from:),
                        formatTimestamp: fmt.subscriptionTime.string(from:)
                    )
                    HStack(spacing: 8) {
                        Text(presentation.primaryText(at: now, language: language, formatDay: fmt.isoDay.string(from:)))
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundStyle(presentation.needsUpdate(at: now) ? Color.orange : Color.secondary)
                            .help(subscriptionDetail)
                            .accessibilityHint(subscriptionDetail)
                        if let usage = usageState.displayedUsage {
                            Text(resetCreditsText(for: usage))
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minHeight: 50)
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .modifier(HoverRowBackground(isActive: isActive))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    @ViewBuilder
    private func usageContent(formatters fmt: Formatters) -> some View {
        switch usageState {
        case .idle:
            Text("\(text("usage")) -")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        case let .unavailable(message):
            Text(text(workspaceReverted ? "workspace_reselect" : "usage_unavailable"))
                .font(.system(size: 10.5))
                .foregroundStyle(workspaceReverted ? Color.orange : Color.secondary)
                .help(message)
        case let .loaded(usage), let .stale(usage, _):
            if account.provider == .antigravity {
                antigravityUsageContent(usage, formatters: fmt)
            } else if showsFiveHourUsage {
                expandedUsageContent(usage, formatters: fmt)
            } else {
                compactWeeklyUsageContent(usage)
            }
        }
    }

    @ViewBuilder
    private func antigravityUsageContent(_ usage: WeeklyUsage, formatters fmt: Formatters) -> some View {
        let primaryLabel = usage.primaryGroupName ?? "Gemini"
        let secondaryGroups = usage.secondaryGroups ?? []
        if showsFiveHourUsage {
            VStack(spacing: 5) {
                if let remaining = usage.fiveHourRemainingPercent {
                    limitRow(
                        title: "\(primaryLabel) \(text("five_hour"))",
                        remainingPercent: remaining,
                        resetsAt: usage.fiveHourResetsAt,
                        includesDate: false,
                        formatters: fmt,
                        labelWidth: 64
                    )
                }
                limitRow(
                    title: "\(primaryLabel) \(text("weekly"))",
                    remainingPercent: usage.remainingPercent,
                    resetsAt: usage.resetsAt,
                    includesDate: true,
                    formatters: fmt,
                    labelWidth: 64
                )
                ForEach(secondaryGroups, id: \.name) { group in
                    if let remaining = group.fiveHourRemainingPercent {
                        limitRow(
                            title: "\(group.name) \(text("five_hour"))",
                            remainingPercent: remaining,
                            resetsAt: group.fiveHourResetsAt,
                            includesDate: false,
                            formatters: fmt,
                            labelWidth: 64
                        )
                    }
                    limitRow(
                        title: "\(group.name) \(text("weekly"))",
                        remainingPercent: group.remainingPercent,
                        resetsAt: group.resetsAt,
                        includesDate: true,
                        formatters: fmt,
                        labelWidth: 64
                    )
                }
            }
        } else if !secondaryGroups.isEmpty {
            VStack(spacing: 5) {
                limitRow(
                    title: primaryLabel,
                    remainingPercent: usage.remainingPercent,
                    resetsAt: usage.resetsAt,
                    includesDate: true,
                    formatters: fmt,
                    labelWidth: 46
                )
                ForEach(secondaryGroups, id: \.name) { group in
                    limitRow(
                        title: group.name,
                        remainingPercent: group.remainingPercent,
                        resetsAt: group.resetsAt,
                        includesDate: true,
                        formatters: fmt,
                        labelWidth: 46
                    )
                }
            }
        } else {
            compactWeeklyUsageContent(usage, label: primaryLabel)
        }
    }

    private func compactWeeklyUsageContent(_ usage: WeeklyUsage, label: String? = nil) -> some View {
        HStack(spacing: 7) {
            Text(label ?? text("usage"))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)

            if let message = usageState.refreshError {
                warningIcon(message)
            }

            UsageBar(remainingPercent: usage.remainingPercent)
                .accessibilityLabel(label ?? text("usage"))
                .accessibilityValue("\(usage.remainingPercent)\(text("left"))")

            Text("\(usage.remainingPercent)\(text("left"))")
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func expandedUsageContent(_ usage: WeeklyUsage, formatters fmt: Formatters) -> some View {
        VStack(spacing: 5) {
            if let remaining = usage.fiveHourRemainingPercent,
               let resetsAt = usage.fiveHourResetsAt {
                limitRow(
                    title: text("five_hour"),
                    remainingPercent: remaining,
                    resetsAt: resetsAt,
                    includesDate: false,
                    formatters: fmt
                )
            }
            limitRow(
                title: text("weekly"),
                remainingPercent: usage.remainingPercent,
                resetsAt: usage.resetsAt,
                includesDate: true,
                formatters: fmt
            )
        }
    }

    private func limitRow(
        title: String,
        remainingPercent: Int,
        resetsAt: Date?,
        includesDate: Bool,
        formatters fmt: Formatters,
        labelWidth: CGFloat = 38
    ) -> some View {
        HStack(spacing: 7) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: labelWidth, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)

            UsageBar(remainingPercent: remainingPercent)
                .accessibilityLabel(title)
                .accessibilityValue("\(remainingPercent)\(text("left"))")

            Text("\(remainingPercent)%")
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 31, alignment: .trailing)

            if let resetsAt {
                Text(resetText(for: resetsAt, includesDate: includesDate, formatters: fmt))
                    .font(.system(size: 9.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private func warningIcon(_ message: String) -> some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 9))
            .foregroundStyle(.orange)
            .help(message)
            .accessibilityLabel(message)
    }

    private func text(_ key: String) -> String {
        L10n.string(key, language: language)
    }

    private func resetCreditsText(for usage: WeeklyUsage) -> String {
        let count = usage.resetCreditsRemaining.map(String.init) ?? text("unknown")
        return "\(text("reset_credits")): \(count)"
    }

    private func resetText(for resetsAt: Date, includesDate: Bool, formatters fmt: Formatters) -> String {
        let date = includesDate ? fmt.resetWithDate.string(from: resetsAt) : fmt.resetTimeOnly.string(from: resetsAt)
        return "\(text("resets")) \(date)"
    }
}

private struct HoverRowBackground: ViewModifier {
    let isActive: Bool
    @ViewState private var isHovering = false

    func body(content: Content) -> some View {
        content
            .background(
                isActive ? Color.accentColor.opacity(0.10) : Color.primary.opacity(isHovering ? 0.055 : 0),
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .onHover { isHovering = $0 }
    }
}

private struct UsageBar: View {
    let remainingPercent: Int

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.primary.opacity(0.12))
            ProgressCapsule(fraction: fraction)
                .fill(Color.accentColor)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 3)
    }

    private var fraction: CGFloat {
        CGFloat(min(max(remainingPercent, 0), 100)) / 100
    }
}

private struct ProgressCapsule: Shape {
    let fraction: CGFloat

    func path(in rect: CGRect) -> Path {
        let width = rect.width * fraction
        guard width > 0, rect.height > 0 else { return Path() }
        let filled = CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height)
        return Capsule().path(in: filled)
    }
}
