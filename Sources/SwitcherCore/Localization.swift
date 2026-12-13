import Foundation
#if canImport(Darwin)
import os
#endif

// Shared product copy for both native platform clients.

public enum L10n {
    public static var resolvedSystemLanguage: AppLanguage {
        system.value
    }

    public static func allStrings(language: AppLanguage) -> [String: String] {
        switch language == .system ? system.value : language {
        case .simplifiedChinese: simplifiedChineseTable
        case .italian: italianTable
        case .english, .system: englishTable
        }
    }

    public static func string(_ key: String, language: AppLanguage) -> String {
        allStrings(language: language)[key] ?? key
    }

    private static let system = SystemLanguage()

    private final class SystemLanguage: @unchecked Sendable {
        #if canImport(Darwin)
        private let state = OSAllocatedUnfairLock<AppLanguage?>(initialState: nil)
        #else
        private let lock = NSLock()
        private var cached: AppLanguage?
        #endif

        init() {
            #if canImport(Darwin)
            // This singleton and its observer live for the lifetime of the process.
            _ = NotificationCenter.default.addObserver(forName: NSLocale.currentLocaleDidChangeNotification,
                                                        object: nil, queue: nil) { [self] _ in
                state.withLock { $0 = nil }
            }
            #endif
        }

        var value: AppLanguage {
            #if canImport(Darwin)
            state.withLock { cached in
                if let cached { return cached }
                let language = systemLanguage(for: Locale.preferredLanguages.first ?? Locale.autoupdatingCurrent.identifier)
                cached = language
                return language
            }
            #else
            lock.withLock {
                if let cached { return cached }
                let language = systemLanguage(for: Locale.preferredLanguages.first ?? Locale.autoupdatingCurrent.identifier)
                cached = language
                return language
            }
            #endif
        }
    }

    public static func systemLanguage(for identifier: String) -> AppLanguage {
        let code = identifier.split(maxSplits: 1, whereSeparator: { $0 == "-" || $0 == "_" }).first?.lowercased()
        switch code {
        case "zh": return .simplifiedChinese
        case "it": return .italian
        default: return .english
        }
    }

    private static let englishTable = tables[.english]!
    private static let simplifiedChineseTable = englishTable.merging(tables[.simplifiedChinese]!) { _, translation in translation }
    private static let italianTable = englishTable.merging(tables[.italian]!) { _, translation in translation }

    private static let tables: [AppLanguage: [String: String]] = [
        .english: [
            "settings_general": "General",
            "popover_account_rows": "Visible Account Rows",
            "settings_automation": "Automation",
            "low_usage_reminder": "Low Usage Reminder",
            "low_usage_off": "Off",
            "low_usage_title": "Low Codex Usage",
            "low_usage_message": "%@ has %@ left in the %@ window.",
            "low_usage_permission": "Allow notifications for Codex Account Switcher in System Settings.",
            "low_usage_app_bundle": "Open the installed app to use notifications.",
            "auto_reset": "Use resets before expiry",
            "auto_reset_hint": "Uses saved accounts’ resets 10 minutes before expiry. Keep the app running and computer awake.",
            "open_reset_log": "Open Log Folder",
            "settings_updates": "Software Update",
            "update_available": "Version %@ available",
            "update_action": "Update…",
            "update_installing": "Installing…",
            "current_version": "Version %@",
            "check_for_updates": "Check for Updates",
            "automatically_check_updates": "Check for updates automatically",
            "update_check_hint": "Checks hourly. A blue dot indicates a new version.",
            "update_check_failed": "Update check failed.",
            "update_downloading": "Downloading update… %@%",
            "update_download_failed": "Update download failed.",
            "update_verify_failed": "Update verification failed. The download was discarded.",
            "update_readonly_fallback": "This folder is read-only. Opened the download page instead.",
            "usage": "Usage",
            "five_hour": "5h",
            "weekly": "7d",
            "usage_unavailable": "Usage unavailable",
            "workspace_sign_in_again": "Wrong workspace: remove and add again",
            "reset_credits": "Resets left",
            "subscription_live_pending": "Subscription: pending",
            "subscription_live_until": "Valid until %@",
            "subscription_live_active": "Subscription active",
            "subscription_live_inactive": "No active subscription",
            "subscription_live_free": "Free plan",
            "subscription_live_needs_update": "Needs update",
            "subscription_live_source": "Source: ChatGPT subscription service",
            "subscription_live_updated": "Updated %@",
            "subscription_live_plan": "Plan: %@",
            "subscription_live_status_active": "Subscription status: active",
            "subscription_live_status_inactive": "Subscription status: inactive",
            "subscription_live_renew_on": "Automatic renewal: on",
            "subscription_live_renew_off": "Automatic renewal: off",
            "subscription_live_renew_unknown": "Automatic renewal: unknown",
            "subscription_live_delinquent_yes": "Payment delinquent: yes",
            "subscription_live_delinquent_no": "Payment delinquent: no",
            "subscription_live_delinquent_unknown": "Payment delinquent: unknown",
            "subscription_live_last_success": "Last successful update: %@",
            "subscription_live_never_succeeded": "Updated: awaiting the first successful sync",
            "subscription_live_stale_hint": "Needs update. The displayed result is from the last successful sync.",
            "subscription_live_refresh_failed": "Refresh failed: %@",
            "subscription_live_history": "Historical login snapshot (not live): valid until %@; last checked %@.",
            "subscription_refresh_pending": "Waiting to refresh subscription information.",
            "subscription_refresh_failed": "Subscription information could not be refreshed.",
            "unknown": "Unknown",
            "left": "% left",
            "resets": "Resets",
            "manage": "Manage Accounts",
            "settings": "Settings",
            "quit": "Quit",
            "switch_title": "Switch to %@?",
            "switch_body_windows": "Codex Desktop and its child processes will be forcibly stopped, then Desktop will reopen. Running tasks will be interrupted and unsaved state may be lost. Finish or stop Desktop tasks before switching. Independently started CLI sessions stay open; new CLI sessions use the selected account.",
            "switch_body": "Codex Desktop will close and reopen. Finish or stop running Desktop tasks first. If Desktop asks to quit, complete its quit dialog. Switching stops if Desktop cannot exit normally. Existing CLI sessions stay open; new CLI sessions use the selected account.",
            "cancel": "Cancel",
            "switch": "Switch Account",
            "accounts": "Accounts",
            "drag_to_reorder": "Drag to reorder",
            "edit_account_note": "Edit Account Note",
            "account_note": "Account note",
            "save_account_note": "Save Note",
            "account_note_hint": "Leave blank to remove the note.",
            "back": "Back",
            "add_account": "Add Account",
            "cancel_add_account": "Cancel Adding Account",
            "remove": "Remove",
            "active": "Active",
            "remove_title": "Remove %@?",
            "remove_body": "This removes only the saved local profile from this Mac.",
            "remove_body_windows": "This removes only the saved local profile from this PC.",
            "launch_at_login": "Launch at Login",
            "launch_at_login_requires_approval": "Approval is required in System Settings.",
            "launch_at_login_unavailable": "macOS could not find this Login Item.",
            "open_system_settings": "Open System Settings",
            "show_menu_bar_percentage": "Show Percentage in Menu Bar",
            "show_tray_percentage": "Show Percentage in System Tray",
            "status_bar_usage_window": "Status Bar Usage",
            "status_bar_usage_window_hint": "When a 5-hour window is unavailable, the percentage and reminders use the 7-day quota.",
            "show_five_hour_usage": "Show 5-hour Usage",
            "language": "Language",
            "system_default": "System Default",
            "english": "English",
            "simplified_chinese": "简体中文",
            "italian": "Italiano",
            "sign_in_hint": "A browser window will open for Codex sign-in.",
            "sign_in_pending_hint": "Complete sign-in in the browser, or cancel here if you closed it.",
            "no_accounts": "No saved accounts",
            "ok": "OK",
            "operation_failed": "Operation failed",
            "switch_failed": "Account switch failed",
            "register_current_account": "Register Current Account",
            "active_unconfirmed": "Active account could not be confirmed",
            "switched_reopen_title": "Account switched",
            "switched_reopen_message": "The selected account is active, but Codex Desktop could not be reopened. Open Codex manually to continue.",
        ],
        .simplifiedChinese: [
            "settings_general": "通用",
            "popover_account_rows": "可见账号行数",
            "settings_automation": "自动化",
            "low_usage_reminder": "低额度提醒",
            "low_usage_off": "关闭",
            "low_usage_title": "Codex 额度不足",
            "low_usage_message": "%@ 还剩 %@ 的 %@ 额度。",
            "low_usage_permission": "请在系统设置中允许 Codex Account Switcher 发送通知。",
            "low_usage_app_bundle": "请打开已安装的应用以使用通知。",
            "auto_reset": "到期前自动使用 reset",
            "auto_reset_hint": "到期前 10 分钟自动使用所有已保存账号的 reset；应用须运行且电脑保持唤醒。",
            "open_reset_log": "打开日志文件夹",
            "settings_updates": "软件更新",
            "update_available": "发现新版本 %@",
            "update_action": "更新…",
            "update_installing": "正在安装…",
            "current_version": "当前版本 %@",
            "check_for_updates": "检查更新",
            "automatically_check_updates": "自动检查更新",
            "update_check_hint": "每小时检查一次，有新版本时显示蓝点。",
            "update_check_failed": "检查更新失败。",
            "update_downloading": "正在下载更新… %@%",
            "update_download_failed": "更新下载失败。",
            "update_verify_failed": "更新签名校验失败，已丢弃安装包。",
            "update_readonly_fallback": "当前目录不可写，已改为打开下载页面。",
            "usage": "用量",
            "five_hour": "5 小时",
            "weekly": "7 天",
            "usage_unavailable": "用量暂不可用",
            "workspace_sign_in_again": "工作区不符：请移除后重新添加",
            "reset_credits": "重置次数",
            "subscription_live_pending": "订阅日期：待同步",
            "subscription_live_until": "有效至 %@",
            "subscription_live_active": "订阅已生效",
            "subscription_live_inactive": "无有效订阅",
            "subscription_live_free": "免费方案",
            "subscription_live_needs_update": "待更新",
            "subscription_live_source": "数据来源：ChatGPT 订阅服务",
            "subscription_live_updated": "更新于 %@",
            "subscription_live_plan": "方案：%@",
            "subscription_live_status_active": "订阅状态：已生效",
            "subscription_live_status_inactive": "订阅状态：未生效",
            "subscription_live_renew_on": "自动续费：已开启",
            "subscription_live_renew_off": "自动续费：未开启",
            "subscription_live_renew_unknown": "自动续费：未知",
            "subscription_live_delinquent_yes": "欠费状态：是",
            "subscription_live_delinquent_no": "欠费状态：否",
            "subscription_live_delinquent_unknown": "欠费状态：未知",
            "subscription_live_last_success": "上次成功更新时间：%@",
            "subscription_live_never_succeeded": "更新时间：尚未成功同步",
            "subscription_live_stale_hint": "待更新。当前显示的是上次成功同步的结果。",
            "subscription_live_refresh_failed": "刷新失败：%@",
            "subscription_live_history": "历史登录快照（非实时）：有效至 %@；最近核验于 %@。",
            "subscription_refresh_pending": "正在等待更新订阅信息。",
            "subscription_refresh_failed": "订阅信息暂时无法更新。",
            "unknown": "未知",
            "left": "% 剩余",
            "resets": "重置于",
            "manage": "管理账号",
            "settings": "设置",
            "quit": "退出应用",
            "switch_title": "切换到 %@？",
            "switch_body_windows": "将强制结束 Codex Desktop 及其子进程，然后重新打开 Desktop。正在运行的任务会被中断，未保存的状态可能丢失。请先完成或停止 Desktop 任务再切换。独立启动的 CLI 会话保持运行，新 CLI 会话将使用所选账号。",
            "switch_body": "Codex Desktop 将关闭并重新打开。请先完成或停止正在运行的 Desktop 任务。如果 Desktop 显示退出提示，请处理该提示；无法正常退出时会停止切换。现有 CLI 会话保持运行，新 CLI 会话将使用所选账号。",
            "cancel": "取消",
            "switch": "切换账号",
            "accounts": "账号",
            "drag_to_reorder": "拖动调整顺序",
            "edit_account_note": "编辑账号备注",
            "account_note": "账号备注",
            "save_account_note": "保存备注",
            "account_note_hint": "留空可移除备注。",
            "back": "返回",
            "add_account": "添加账号",
            "cancel_add_account": "取消添加账号",
            "remove": "移除",
            "active": "当前",
            "remove_title": "移除 %@？",
            "remove_body": "此操作只会移除这台 Mac 上保存的本地账号档案。",
            "remove_body_windows": "此操作只会移除这台电脑上保存的本地账号档案。",
            "launch_at_login": "登录时自动启动",
            "launch_at_login_requires_approval": "需要在系统设置中允许此登录项。",
            "launch_at_login_unavailable": "macOS 找不到此登录项。",
            "open_system_settings": "打开系统设置",
            "show_menu_bar_percentage": "在菜单栏显示百分比",
            "show_tray_percentage": "在系统托盘显示百分比",
            "status_bar_usage_window": "状态栏显示额度",
            "status_bar_usage_window_hint": "账号没有 5 小时额度时，状态栏百分比和低额度提醒使用 7 天额度。",
            "show_five_hour_usage": "显示 5 小时用量",
            "language": "语言",
            "system_default": "跟随系统",
            "english": "English",
            "simplified_chinese": "简体中文",
            "italian": "Italiano",
            "sign_in_hint": "将打开浏览器进行 Codex 登录。",
            "sign_in_pending_hint": "请在浏览器完成登录；如果已关闭页面，可在此取消。",
            "no_accounts": "暂无已保存账号",
            "ok": "好",
            "operation_failed": "操作失败",
            "switch_failed": "账号切换失败",
            "register_current_account": "登记当前登录账号",
            "active_unconfirmed": "无法确认当前账号",
            "switched_reopen_title": "账号已切换",
            "switched_reopen_message": "所选账号已经生效，但 Codex Desktop 未能重新打开。请手动打开 Codex 继续使用。",
        ],
        .italian: [
            "settings_general": "Generali",
            "popover_account_rows": "Righe account visibili",
            "settings_automation": "Automazione",
            "low_usage_reminder": "Avviso quota bassa",
            "low_usage_off": "Disattivato",
            "low_usage_title": "Quota Codex quasi esaurita",
            "low_usage_message": "Per %@ resta il %@ della quota %@.",
            "low_usage_permission": "Consenti le notifiche di Codex Account Switcher nelle Impostazioni di Sistema.",
            "low_usage_app_bundle": "Apri l’app installata per usare le notifiche.",
            "auto_reset": "Usa i reset prima della scadenza",
            "auto_reset_hint": "Usa i reset di tutti gli account salvati a partire da 10 minuti prima della scadenza. Tieni l’app aperta e il computer attivo.",
            "open_reset_log": "Apri cartella dei log",
            "settings_updates": "Aggiornamenti software",
            "update_available": "Versione %@ disponibile",
            "update_action": "Aggiorna…",
            "update_installing": "Installazione…",
            "current_version": "Versione %@",
            "check_for_updates": "Verifica aggiornamenti",
            "automatically_check_updates": "Verifica automaticamente gli aggiornamenti",
            "update_check_hint": "Controlla ogni ora. Un punto blu indica una nuova versione.",
            "update_check_failed": "Verifica degli aggiornamenti non riuscita.",
            "update_downloading": "Download aggiornamento… %@%",
            "update_download_failed": "Download dell'aggiornamento non riuscito.",
            "update_verify_failed": "Verifica dell'aggiornamento non riuscita. Il file scaricato è stato eliminato.",
            "update_readonly_fallback": "Questa cartella è di sola lettura. Aperta la pagina di download.",
            "usage": "Utilizzo",
            "five_hour": "5 h",
            "weekly": "7 gg",
            "usage_unavailable": "Utilizzo non disponibile",
            "workspace_sign_in_again": "Workspace errato: rimuovi e aggiungi di nuovo",
            "reset_credits": "Reset disponibili",
            "subscription_live_pending": "Abbonamento in attesa di sincronizzazione",
            "subscription_live_until": "Valido fino al %@",
            "subscription_live_active": "Abbonamento attivo",
            "subscription_live_inactive": "Nessun abbonamento attivo",
            "subscription_live_free": "Piano gratuito",
            "subscription_live_needs_update": "Da aggiornare",
            "subscription_live_source": "Fonte: servizio abbonamenti di ChatGPT",
            "subscription_live_updated": "Aggiornato il %@",
            "subscription_live_plan": "Piano: %@",
            "subscription_live_status_active": "Stato abbonamento: attivo",
            "subscription_live_status_inactive": "Stato abbonamento: inattivo",
            "subscription_live_renew_on": "Rinnovo automatico: attivo",
            "subscription_live_renew_off": "Rinnovo automatico: disattivato",
            "subscription_live_renew_unknown": "Rinnovo automatico: sconosciuto",
            "subscription_live_delinquent_yes": "Pagamento in arretrato: sì",
            "subscription_live_delinquent_no": "Pagamento in arretrato: no",
            "subscription_live_delinquent_unknown": "Pagamento in arretrato: stato sconosciuto",
            "subscription_live_last_success": "Ultimo aggiornamento riuscito: %@",
            "subscription_live_never_succeeded": "In attesa della prima sincronizzazione riuscita",
            "subscription_live_stale_hint": "È visualizzato il risultato dell’ultima sincronizzazione riuscita.",
            "subscription_live_refresh_failed": "Aggiornamento non riuscito: %@",
            "subscription_live_history": "Dati del login salvato: valido fino al %@, ultima verifica il %@.",
            "subscription_refresh_pending": "In attesa di aggiornare i dati dell’abbonamento.",
            "subscription_refresh_failed": "Impossibile aggiornare i dati dell’abbonamento.",
            "unknown": "Sconosciuto",
            "left": "% rimanente",
            "resets": "Ripristino:",
            "manage": "Gestisci account",
            "settings": "Impostazioni",
            "quit": "Esci",
            "switch_title": "Passare a %@?",
            "switch_body_windows": "Codex Desktop e i suoi processi secondari verranno terminati forzatamente, poi Desktop verrà riaperto. Le attività in corso saranno interrotte e i dati non salvati potrebbero andare persi. Completa o interrompi le attività di Desktop prima di cambiare account. Le sessioni CLI avviate separatamente restano aperte; le nuove sessioni CLI useranno l'account selezionato.",
            "switch_body": "Codex Desktop verrà chiuso e riaperto. Completa o interrompi prima le attività di Desktop in corso. Se Desktop chiede di uscire, conferma la richiesta. Se Desktop non si chiude normalmente, il cambio account si interrompe. Le sessioni CLI esistenti restano aperte; quelle nuove useranno l'account selezionato.",
            "cancel": "Annulla",
            "switch": "Cambia account",
            "accounts": "Account",
            "drag_to_reorder": "Trascina per riordinare",
            "edit_account_note": "Modifica nota account",
            "account_note": "Nota account",
            "save_account_note": "Salva nota",
            "account_note_hint": "Lascia vuoto per rimuovere la nota.",
            "back": "Indietro",
            "add_account": "Aggiungi account",
            "cancel_add_account": "Annulla aggiunta account",
            "remove": "Rimuovi",
            "active": "Attivo",
            "remove_title": "Rimuovere %@?",
            "remove_body": "Questa operazione rimuove solo il profilo salvato su questo Mac.",
            "remove_body_windows": "Questa operazione rimuove solo il profilo salvato su questo PC.",
            "launch_at_login": "Avvia all'accesso",
            "launch_at_login_requires_approval": "È necessaria l'autorizzazione nelle Impostazioni di Sistema.",
            "launch_at_login_unavailable": "macOS non trova questo elemento di login.",
            "open_system_settings": "Apri Impostazioni di Sistema",
            "show_menu_bar_percentage": "Mostra percentuale nella barra dei menu",
            "show_tray_percentage": "Mostra percentuale nell'area di notifica",
            "status_bar_usage_window": "Utilizzo nella barra di stato",
            "status_bar_usage_window_hint": "Se la quota di 5 ore non è disponibile, la percentuale e gli avvisi usano la quota di 7 giorni.",
            "show_five_hour_usage": "Mostra utilizzo su 5 ore",
            "language": "Lingua",
            "system_default": "Lingua di sistema",
            "english": "English",
            "simplified_chinese": "简体中文",
            "italian": "Italiano",
            "sign_in_hint": "Si aprirà una finestra del browser per accedere a Codex.",
            "sign_in_pending_hint": "Completa l'accesso nel browser oppure annulla qui se hai chiuso la finestra.",
            "no_accounts": "Nessun account salvato",
            "ok": "OK",
            "operation_failed": "Operazione non riuscita",
            "switch_failed": "Cambio account non riuscito",
            "register_current_account": "Registra account attuale",
            "active_unconfirmed": "Impossibile verificare l'account attivo",
            "switched_reopen_title": "Account cambiato",
            "switched_reopen_message": "L'account selezionato è attivo, ma Codex Desktop non è stato riaperto. Apri Codex manualmente per continuare.",
        ],
    ]
}
