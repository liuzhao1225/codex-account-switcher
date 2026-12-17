# System Design

## 1. Core Operation

Codex Account Switcher manages multiple local authentication snapshots for Codex and Antigravity CLI on macOS and Windows. For Codex, it replaces the active credential in `CODEX_HOME` (`~/.codex/auth.json` on macOS, `%USERPROFILE%\.codex\auth.json` on Windows) atomically and safely. For Antigravity CLI, it switches the global OS keyring entry (`service="gemini", account="antigravity"` on macOS Keychain, `gemini:antigravity` in Windows Credential Manager) and keeps `~/.gemini/antigravity-cli/antigravity-oauth-token` synchronized when present.

## 2. Module Layout

```text
Sources/
├── SwitcherCore/             Cross-platform state, storage, switching, RPC, live subscription, auto-reset, L10n
├── SwitcherHost/             Typed single-pass JSON stdio bridge for Windows
├── SwitcherPlatform/         Win32 private ACLs, extended-length directory removal, atomic writes, Credential Manager primitives
└── CodexAccountSwitcher/     macOS SwiftUI MenuBarExtra UI, AppKit Desktop controller, Sparkle updater

windows/
├── CodexAccountSwitcher/     Windows WPF window & system-tray application
├── CodexAccountSwitcher.Core/ CoreClient stdio transport, Desktop process-tree handoff, runtime extraction
└── CodexAccountSwitcher.*Checks/ Windows transport, process-tree, and WPF UI checks
```

## 3. Local Storage

Under `~/Library/Application Support/Codex Account Switcher/` (macOS, `0700` dirs / `0600` files) or `%LOCALAPPDATA%\Codex Account Switcher\` (Windows, current-user protected DACL):

- `accounts.json` — Ordered saved `AccountProfile` entries (`provider`: `codex` or `antigravity`, plus optional account notes), `activeAccountID`, and `activeAntigravityAccountID`.
- `accounts/<profile-id>/auth.json` — Isolated Codex credential snapshot per saved Codex account.
- `accounts/<profile-id>/antigravity-oauth-token` — Isolated Antigravity CLI OAuth token snapshot per saved Antigravity account.
- `settings.json` — Language, status-bar/tray usage window, 5-hour visibility, visible popover rows (3/5/8), low-usage reminder threshold (1–99%), and `autoResetEnabled`.
- `usage-cache.json` — Last normalized weekly/5-hour usage per profile for instant display on launch.
- `subscription-cache.json` — Cached `LiveSubscription` metadata per `(profileID, accountID)`.
- `auto-reset.jsonl` — Bounded, crash-resilient log of automatic reset checkpoints, attempts, and readback verifications (automatically compacted above 256 KB / 500 entries; legacy `reset-expiry-experiment.jsonl` is migrated automatically).

## 4. Switching Sequence (`SwitchService`)

1. Validate target profile existence and preflight active registry state.
2. `closeDesktop`:
   - macOS requests graceful termination of `com.openai.codex` (`/Applications/Codex.app` or `/Applications/ChatGPT.app`) and waits up to 30s.
   - Windows terminates matched Codex Desktop process trees (`DesktopProcessTree`) while preserving independent CLI sessions.
   - If Codex Desktop is not installed, `closeDesktop` and `reopenDesktop` succeed as no-ops for CLI-only users.
3. `saveCurrentCredential`: Verify the live `auth.json` matches the expected active profile and copy it back into `accounts/<active-id>/auth.json`.
4. `activateTargetCredential`: Atomically install `accounts/<target-id>/auth.json` into `CODEX_HOME/auth.json`.
5. `verifyTargetIdentity`: Confirm the newly installed credential decodes to the target profile identity; otherwise restore the previous credential.
6. `commitActiveAccountID`: Persist the new `activeAccountID` and `lastUsedAt` in `accounts.json` (restoring the previous credential if saving fails).
7. `reopenDesktop`: Reopen Codex Desktop when installed; surface a dedicated non-fatal warning if reopen fails after activation.

For Antigravity accounts, `SwitchService` skips `closeDesktop` and `reopenDesktop`, saves the live keyring credential back to the active profile, writes and verifies the target credential in the OS keyring (`SystemAntigravityActiveCredentialStore`), and commits `activeAntigravityAccountID` (restoring the previous credential on verification or commit failure).

## 5. Isolated CLI Transports (`CodexClient` & `AntigravityClient`)

- Every child `codex app-server` runs with:
  - `-c cli_auth_credentials_store="file"`
  - `-c features.plugins=false`
  - `-c features.remote_plugin=false`
  - `-c features.apps=false`
  - `-c features.shell_snapshot=false`
- Login-shell environment resolution (`PATH`, `CODEX_CLI_PATH`) runs asynchronously off Swift's cooperative thread pool with a 5-second timeout and is cached for 5 minutes.
- Official `@openai/codex` npm wrappers (`bin/codex.js` and Windows `codex.cmd`) unwrap directly to their native vendor binary so process lifecycle management tracks the real `codex` process.
- Per-profile quota sessions (`UsageSession`) coalesce rapid UI reads, write a minimal `switcher-quota-model-catalog.json` inside the profile home (`-c model_catalog_json=...`, including legacy `ModelInfo` fields for older Codex CLIs and falling back without `-c model_catalog_json=...` if a CLI rejects the catalog schema on startup) so `app-server` avoids fetching remote model catalogs on startup, and expire after 90 seconds of inactivity so child processes exit cleanly between 5-minute background polls.
- Saved-profile RPCs (`readWeeklyUsage`, `readIdentity`, `refreshIdentity`, `consumeResetCredit`) strip inherited Codex/OpenAI credential and endpoint override environment variables via `CodexClient.profileEnvironment(_:)` so each child `app-server` authenticates strictly from its isolated `CODEX_HOME`. Identity parsing reads `workspaceRouting.chatgptAccountId` alongside legacy account ID fields and cross-checks local credential metadata; quota reads reject responses whose top-level `accountId` conflicts with the target workspace.
- `AntigravityClient` auto-discovers `antigravity` / `agy` from `ANTIGRAVITY_EXECUTABLE`, `PATH`, common user bin directories, and T3 Code's managed `~/.t3/tools/antigravity-acp/<platform>/active.json`. Both `antigravity login` and `antigravity usage --json` run in isolated temporary `HOME` directories with `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`, `AGY_UNIFIED_LOGIN=0`, and `AGY_CLI_DISABLE_AUTO_UPDATE=true` (and stripped `SSH_*` variables for loopback browser login), keeping the active OS keyring untouched during background quota polling and new account sign-ins.

## 6. Live Subscription Refresh & Auto-Reset

- `LiveSubscriptionClient` queries `https://chatgpt.com/backend-api/subscriptions` for each profile after quota reads complete. On HTTP 401 for an inactive profile, `AccountController` runs a single isolated token renewal (`account/read` with `refreshToken: true`) with a 6-hour per-profile backoff; active Desktop credentials are never rotated in the background.
- `AutoReset` schedules reads at 10, 5, and 1 minute before expiring `codexRateLimits` credits, persists `reset_attempt` before calling `account/rateLimitResetCredit/consume`, verifies consumption via a follow-up usage read, and isolates transient failures per credit without disabling automation for other accounts.
