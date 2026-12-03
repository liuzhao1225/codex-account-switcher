<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/account-switcher-logo-white.png">
    <img src="assets/account-switcher-logo.png" width="96" height="96" alt="Codex Account Switcher logo">
  </picture>
</p>

<h1 align="center">Codex Account Switcher</h1>

<p align="center">
  <strong>Switch Codex accounts on macOS and Windows.</strong><br>
  Add accounts once, then choose when you need them. No Terminal commands or config-file editing.
</p>

<p align="center">
  <a href="https://github.com/amosnothing/codex-account-switcher/releases"><img alt="Release" src="https://img.shields.io/github/v/release/amosnothing/codex-account-switcher?sort=semver&label=release&color=2563eb"></a>
  <img alt="macOS 14 or later" src="https://img.shields.io/badge/macOS-14%2B-171513?logo=apple&logoColor=white">
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-arm64-171513">
  <img alt="Windows 10/11 x64" src="https://img.shields.io/badge/Windows-10%2F11%20x64-171513">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-171513"></a>
</p>

<p align="center">
  <a href="https://github.com/amosnothing/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-arm64.dmg"><b>Download free for Mac</b></a> ·
  <a href="https://github.com/amosnothing/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-windows-x64.exe"><b>Download free for Windows</b></a> ·
  <a href="https://amosnothing.github.io/codex-account-switcher/"><b>Website</b></a> ·
  <a href="https://github.com/amosnothing/codex-account-switcher/discussions"><b>Discussions</b></a>
</p>

<p align="center">
  English · <a href="README.zh-CN.md">中文</a>
</p>

![Native macOS Codex Account Switcher showing saved Codex profiles, usage, and account switching from the menu bar](assets/codex-account-switcher-hero.png)

<p align="center">Created and maintained by <a href="https://liuzhao1225.github.io/codex-account-switcher/about/creator/">Zhao Liu (GitHub: liuzhao1225)</a> · <a href="https://x.com/liuzhao_666">X</a> · <a href="https://space.bilibili.com/1263732318">Bilibili</a></p>

Codex Account Switcher is a free, open-source native app for managing multiple authorized Codex accounts on macOS and Windows. Add personal, work, or client accounts through browser sign-in once, then switch accounts from the macOS menu bar or Windows system tray.

When you confirm a switch, the app closes Codex Desktop (if installed and running), updates `~/.codex/auth.json` atomically, verifies the target identity, and reopens Codex Desktop. CLI-only setups without Codex Desktop installed also switch cleanly. Saved account profiles stay local on your computer.

## Download

Get the [latest unified release](https://github.com/amosnothing/codex-account-switcher/releases/latest) with SHA-256 checksums:

| Platform | Requirements | Download and install |
| --- | --- | --- |
| macOS | macOS 14+, Apple Silicon (arm64) | [Download DMG](https://github.com/amosnothing/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-arm64.dmg), open it, and drag the app to Applications |
| Windows | Windows 10/11, x64 | [Download EXE](https://github.com/amosnothing/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-windows-x64.exe) and run it; no separate .NET or Swift SDK required |

## Features

| Feature | Details |
| --- | --- |
| **Browser sign-in & local registration** | Add new accounts via Codex's browser login flow or register the currently active `~/.codex/auth.json` login. |
| **Safe Desktop & CLI handoff** | Closes Codex Desktop, saves the previous credential, installs and verifies the target credential, and reopens Desktop (or switches `auth.json` directly for CLI-only users). Restores the previous credential if verification fails. |
| **Usage & reset tracking** | Displays 7-day usage by default, optional exact 5-hour usage, selectable status-bar/tray percentage window, remaining banked reset counts, and configurable low-usage notifications. |
| **Live subscription dates** | Refreshes subscription validity, renewal, and delinquency details on both macOS and Windows, with inactive-account 401 token recovery and local caching. |
| **Use resets before expiry** | Opt-in automation that checks and consumes expiring `codexRateLimits` reset credits across saved accounts 10, 5, and 1 minute before expiry, backed by a bounded crash-resilient local log. |
| **Notes, ordering & localization** | Add custom account notes, reorder saved accounts in Manage Accounts, choose 3, 5, or 8 visible popover rows on macOS, and pick System Default, English, Simplified Chinese, or Italian. |

## Privacy & Architecture

- Saved profiles live in `~/Library/Application Support/Codex Account Switcher/` on macOS (`0700` directories, `0600` files) and `%LOCALAPPDATA%\Codex Account Switcher\` on Windows (current-user ACLs).
- Every `codex app-server` session runs with file-backed credentials (`cli_auth_credentials_store="file"`) and disables background plugin/app sync (`features.plugins=false`, `features.remote_plugin=false`, `features.apps=false`, `features.shell_snapshot=false`) so profile folders stay lightweight.
- Idle quota sessions expire after 90 seconds, releasing child processes between 5-minute background polls while reusing warm sessions during active UI interactions.
- No developer-operated proxy, telemetry, or third-party forecast polling is included.

## Development

```bash
git clone https://github.com/amosnothing/codex-account-switcher.git
cd codex-account-switcher
./scripts/run-tests.sh
./scripts/package-local-app.sh
```

### Project layout

```text
Sources/CodexAccountSwitcher/   Native macOS SwiftUI menu-bar app and AppKit/Sparkle adapters
Sources/SwitcherCore/           Shared account store, controller, switching, RPC, subscription & auto-reset
Sources/SwitcherHost/           Typed single-pass JSON stdio host for the Windows client
Sources/SwitcherPlatform/       Win32 private ACLs, extended-path cleanup, and atomic writes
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

Released under the [MIT License](LICENSE). Independent open-source project; not affiliated with or endorsed by OpenAI.

## Manual API configurations

On macOS, switching, editing, and recovering configurations never closes or restarts Codex automatically. A reminder asks you to restart manually when configuration reload is needed.

In **Manage Accounts → Add Manual Configuration**, enter a configuration name, API base URL/domain, and API key. Save, then select it in the account list to switch. The service must support OpenAI Responses. On macOS, every manual configuration uses local routing. There is no model picker or model ID field in Switcher. Switching automatically discovers the current upstream models, preserves their order, and uses the first as the default; legacy pinned models are ignored. Bare domains use `https://domain/v1`; provide the full URL for other paths. Explicit HTTP URLs are supported for local services.

Discovery uses Bearer authentication and the OpenAI-compatible `/v1/models` endpoint, appending `/models` when a version segment already exists. Candidate URLs follow cc-switch’s compatibility-path fallback order, trying another URL only on HTTP 404/405. Both `data[].id` and `models[].slug` / `id` responses are supported, with cancellation and a 15-second timeout per request. Discovered IDs retain upstream order and are deduplicated.

On Mac, the pencil action for a manual configuration opens the full editor for its name, URL, masked key, upstream format, and note. No deletion or recreation is needed; profile identity, creation time, and ordering are retained. Inactive edits only update saved data. Routed edits affect new requests; changes to the model list or API format show a reminder to restart Codex manually. Stale editors cannot overwrite newer configurations, and failed saves roll back. Legacy direct configurations migrate to routing on startup. Exiting restores the previous Codex login or signed-out state, never a manual API direct connection.

Keys stay in private local `auth.json` files and never appear in account metadata or UI snapshots. Adding a configuration does not activate it. Before saving a new configuration and before each manual switch to it (including local routing), Switcher makes a fresh authenticated model-list request to check API connectivity and the authentication response. Failure, timeout, or cancellation prevents saving/switching and leaves Desktop open. This requires a model-list endpoint; it does not send a generation request or verify generation permissions or available credits. Switching updates both credentials and `config.toml`, temporarily overriding root provider, login method, credential storage, and default profile selectors while retaining other settings. Switching back restores the original configuration. API configurations do not poll ChatGPT usage/subscriptions or consume reset credits.

Windows and legacy direct configurations use private `manual-config-state.json`. macOS routing uses `routing-state.json` and `routing-model-catalog.json`. When `config.toml` is edited while an API configuration is active, normal switching retains unrelated settings, comments, and user model changes, restoring only the overlaid login selectors and removing the temporary provider. Switching also accepts an already removed temporary provider. Conflicting provider or login-selector edits still stop switching to protect those changes. The Codex login recovery feature below can back up and replace the damaged configuration. Unsupported complex provider syntax fails explicitly without replacing the existing configuration. Existing terminal sessions and explicit command-line/environment overrides retain Codex's normal precedence.

## Mac recovery to a Codex login

**Restore Codex Account** in **Manage Accounts** restores the browser credentials and configuration saved before entering a manual configuration or routing, without closing or restarting Desktop; restart Codex manually to load the restored configuration. Manual profiles remain saved. Switcher attempts automatic recovery when the active manual configuration is damaged, routing fails to start, or the current routed upstream returns 401 / 403. Direct requests cannot be monitored by Switcher; use the recovery button for their network errors.

Recovery requires a locally saved valid browser login. Expired or revoked credentials may still require login. Private `recovery-backup-*` directories retain files replaced during recovery; `official-account-recovery.json` contains the original login snapshot and credentials. Do not share them. Start a new conversation after recovery; existing CLI sessions must restart to load the restored configuration.

## Mac local routing

Manual configurations support Responses and Chat Completions upstreams. Select any manual configuration in the account list to start routing automatically. The editor has no model selection controls. Switcher installs a complete custom model catalog through `model_catalog_json`, preserving upstream IDs and order without mixing in bundled models. Supported requested models are forwarded; stale models from previous upstreams automatically use the current first-listed model. Restart Codex Desktop manually to use a loopback-only (`127.0.0.1`) router; Switcher never closes or restarts it during configuration changes or recovery. Upstream API keys remain in Switcher's private credentials; Codex receives a random local access credential.

Switches with identical model lists and API formats hot-swap new requests. A changed model list or API format requires a manual Desktop restart to refresh its picker and compatibility settings; existing CLI sessions must restart. Chat conversion temporarily disables Codex built-in web search and supports text, images, function/custom tools, JSON, and SSE. Unsupported Responses-only inputs, built-in tools, and server-side compaction fail explicitly. Native Responses is passed through. Continuation history is memory-only, bounded to 64 entries / 8 MiB; missing history requires resending the full conversation.

**Return to Direct** restores the original account and configuration. Keep Switcher running during routing. Normal exit restores direct files and retains routing preference for the next launch; existing Codex clients must restart after exit to load the direct endpoint. Private `routing-state.json` includes original credentials: do not share it. External edits during active routing are protected; direct edits made while Switcher is closed become the next restoration baseline. After a forced exit, reopen Switcher to reconnect or return to direct mode.

This is a Codex-specific local router, with a 32 MiB request-body limit and up to eight concurrent connections. It does not expose LAN access or implement cc-switch's aggregation, multi-app routing, or automatic failover.
