<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/account-switcher-logo-white.png">
    <img src="assets/account-switcher-logo.png" width="96" height="96" alt="Codex Account Switcher logo">
  </picture>
</p>

<h1 align="center">Codex Account Switcher</h1>

<p align="center">
  <strong>Switch Codex and Antigravity accounts on macOS and Windows.</strong><br>
  Add accounts once, then choose when you need them. No Terminal commands or config-file editing.
</p>

<p align="center">
  <a href="https://github.com/liuzhao1225/codex-account-switcher/releases"><img alt="Release" src="https://img.shields.io/github/v/release/liuzhao1225/codex-account-switcher?sort=semver&label=release&color=2563eb"></a>
  <img alt="macOS 14 or later" src="https://img.shields.io/badge/macOS-14%2B-171513?logo=apple&logoColor=white">
  <img alt="macOS Universal (Apple Silicon & Intel)" src="https://img.shields.io/badge/macOS-Universal%20(arm64%20%2B%20x86__64)-171513">
  <img alt="Windows 10/11 x64" src="https://img.shields.io/badge/Windows-10%2F11%20x64-171513">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-171513"></a>
</p>

<p align="center">
  <a href="https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-universal.dmg"><b>Download free for Mac</b></a> ·
  <a href="https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-windows-x64.exe"><b>Download free for Windows</b></a> ·
  <a href="https://liuzhao1225.github.io/codex-account-switcher/"><b>Website</b></a> ·
  <a href="https://github.com/liuzhao1225/codex-account-switcher/discussions"><b>Discussions</b></a>
</p>

<p align="center">
  English · <a href="README.zh-CN.md">中文</a>
</p>

![Native macOS Codex Account Switcher showing saved Codex profiles, usage, and account switching from the menu bar](assets/codex-account-switcher-hero.png)

<p align="center">Created and maintained by <a href="https://liuzhao1225.github.io/codex-account-switcher/about/creator/">Zhao Liu (GitHub: liuzhao1225)</a> · <a href="https://x.com/liuzhao_666">X</a> · <a href="https://space.bilibili.com/1263732318">Bilibili</a></p>

Codex Account Switcher is a free, open-source native app for managing multiple authorized Codex and Antigravity CLI accounts on macOS and Windows. Add personal, work, or client accounts through browser sign-in once, then switch accounts from grouped sections in the macOS menu bar or Windows system tray.

When switching Codex, the app closes Codex Desktop (if installed and running), updates `~/.codex/auth.json` atomically, verifies the target identity, and reopens Codex Desktop (CLI-only setups switch directly). When switching Antigravity, it updates the Antigravity CLI OS keyring credential (`gemini` / `antigravity-unified` or `antigravity` in macOS Keychain, `gemini:antigravity` in Windows Credential Manager) and keeps the corresponding CLI token file in sync when present without touching Codex Desktop. Saved account profiles stay local on your computer.

## Download

Get the [latest unified release](https://github.com/liuzhao1225/codex-account-switcher/releases/latest) with SHA-256 checksums:

| Platform | Requirements | Download and install |
| --- | --- | --- |
| macOS | macOS 14+, Apple Silicon & Intel (`arm64` + `x86_64`) | [Download DMG](https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-universal.dmg), open it, and drag the app to Applications |
| Windows | Windows 10/11, x64 | [Download EXE](https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-windows-x64.exe) and run it; no separate .NET or Swift SDK required |

## Features

| Feature | Details |
| --- | --- |
| **Browser sign-in & local registration** | Add Codex or Antigravity accounts via isolated browser OAuth login, or register the currently active `~/.codex/auth.json` and Antigravity CLI keyring logins. |
| **Safe switching & rollback** | Codex switches close Codex Desktop, save the previous credential, install and verify the target credential, and reopen Desktop (or switch `auth.json` directly for CLI-only users). Antigravity switches update the OS keyring without touching Codex Desktop. Verification failures restore the previous credential automatically. |
| **Usage & reset tracking** | Displays 7-day usage by default (Gemini & Claude quota groups for Antigravity), optional exact 5-hour usage (falling back automatically to 7-day quota for weekly-only plans), selectable status-bar/tray percentage window, remaining Codex banked reset counts, Codex credit balances when reported, and configurable low-usage notifications. |
| **Live subscription dates** | Refreshes Codex subscription validity, renewal, and delinquency details on both macOS and Windows, with inactive-account 401 token recovery and local caching. |
| **Use resets before expiry** | Opt-in automation that checks and consumes expiring Codex `codexRateLimits` reset credits across saved accounts 10, 5, and 1 minute before expiry, backed by a bounded crash-resilient local log. |
| **Grouped list, notes & localization** | Displays Codex and Antigravity accounts in grouped sections with custom notes, within-group drag reordering, 3 / 5 / 8 visible popover rows on macOS, and System Default, English, Simplified Chinese, or Italian. |

## Privacy & Architecture

- Saved profiles live in `~/Library/Application Support/Codex Account Switcher/` on macOS (`0700` directories, `0600` files) and `%LOCALAPPDATA%\Codex Account Switcher\` on Windows (current-user ACLs).
- Every `codex app-server` session runs with file-backed credentials (`cli_auth_credentials_store="file"`) and disables background plugin/app sync (`features.plugins=false`, `features.remote_plugin=false`, `features.apps=false`, `features.shell_snapshot=false`) so profile folders stay lightweight.
- Antigravity sign-in (`antigravity login`) and quota checks (`antigravity usage --json`) run in isolated temporary `HOME` directories with `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` and `AGY_UNIFIED_LOGIN=0`, so background reads and new logins never touch the active OS keyring.
- Idle Codex quota sessions expire after 90 seconds, releasing child processes between 5-minute background polls while reusing warm sessions during active UI interactions.
- No developer-operated proxy, telemetry, or third-party forecast polling is included.

## Development

```bash
git clone https://github.com/liuzhao1225/codex-account-switcher.git
cd codex-account-switcher
./scripts/run-tests.sh
./scripts/package-local-app.sh
```

### Project layout

```text
Sources/CodexAccountSwitcher/   Native macOS SwiftUI menu-bar app and AppKit/Sparkle adapters
Sources/SwitcherCore/           Shared account store, controller, switching, RPC, subscription & auto-reset
Sources/SwitcherHost/           Typed single-pass JSON stdio host for the Windows client
Sources/SwitcherPlatform/       Win32 private ACLs, extended-path cleanup, atomic writes, and Credential Manager primitives
windows/                        Native Windows WPF/tray client, adapters, and UI/integration checks
Tests/                          Unified Swift Testing suite (core, transport, live subscriptions, macOS UI)
scripts/                        Test runner, local packaging, and release verification scripts
docs/                           Architecture, shared-core protocol, testing, and release documentation
```

## Documentation

- [Documentation index](docs/README.md)
- [System design](docs/system-design.md)
- [Shared core & Windows host](docs/shared-core.md)
- [Testing](docs/testing.md)
- [Platform releases](docs/platform-releases.md)

## License

Released under the [MIT License](LICENSE). Independent open-source project; not affiliated with or endorsed by OpenAI or Google.
