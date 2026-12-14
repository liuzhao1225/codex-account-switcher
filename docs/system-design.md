# System Design

## 1. Core Operation

Codex Account Switcher manages multiple local authentication snapshots for Codex on macOS and Windows. Its primary operation is replacing the active credential in `CODEX_HOME` (`~/.codex/auth.json` on macOS, `%USERPROFILE%\.codex\auth.json` on Windows) atomically and safely.

## 2. Module Layout

```text
Sources/
├── SwitcherCore/             Cross-platform state, storage, switching, RPC, live subscription, auto-reset, L10n
├── SwitcherHost/             Typed single-pass JSON stdio bridge for Windows
├── SwitcherPlatform/         Win32 private ACLs, extended-length directory removal, atomic writes
└── CodexAccountSwitcher/     macOS SwiftUI MenuBarExtra UI, AppKit Desktop controller, Sparkle updater

windows/
├── CodexAccountSwitcher/     Windows WPF window & system-tray application
├── CodexAccountSwitcher.Core/ CoreClient stdio transport, Desktop process-tree handoff, runtime extraction
└── CodexAccountSwitcher.*Checks/ Windows transport, process-tree, and WPF UI checks
```

## 3. Local Storage

Under `~/Library/Application Support/Codex Account Switcher/` (macOS, `0700` dirs / `0600` files) or `%LOCALAPPDATA%\Codex Account Switcher\` (Windows, current-user protected DACL):

- `accounts.json` — Ordered saved `AccountProfile` entries (including optional account notes) and `activeAccountID`.
- `accounts/<profile-id>/auth.json` — Isolated credential snapshot per saved account.
- `settings.json` — Language, status-bar/tray usage window, 5-hour visibility, visible popover rows (3/5/8), low-usage reminder threshold (1–99%), and `autoResetEnabled`.
- `usage-cache.json` — Last normalized weekly/5-hour usage per profile for instant display on launch.
- `subscription-cache.json` — Cached `LiveSubscription` metadata per `(profileID, accountID)`.
- `auto-reset.jsonl` — Bounded, crash-resilient log of automatic reset checkpoints, attempts, and readback verifications (automatically compacted above 256 KB / 500 entries; legacy `reset-expiry-experiment.jsonl` is migrated automatically).

## 4. Switching Sequence (`SwitchService`)

1. Validate target profile existence and preflight active registry state. A target whose saved login has reverted to another workspace (see below) is refused before Desktop closes.
2. `closeDesktop`:
   - macOS requests graceful termination of `com.openai.codex` (`/Applications/Codex.app` or `/Applications/ChatGPT.app`) and waits up to 30s.
   - Windows terminates matched Codex Desktop process trees (`DesktopProcessTree`) while preserving independent CLI sessions.
   - If Codex Desktop is not installed, `closeDesktop` and `reopenDesktop` succeed as no-ops for CLI-only users.
3. `saveCurrentCredential`: Verify the live `auth.json` matches the expected active profile and copy it back into `accounts/<active-id>/auth.json`.
4. `activateTargetCredential`: Atomically install `accounts/<target-id>/auth.json` into `CODEX_HOME/auth.json`.
5. `verifyTargetIdentity`: Confirm the newly installed credential decodes to the target profile identity; otherwise restore the previous credential.
6. `commitActiveAccountID`: Persist the new `activeAccountID` and `lastUsedAt` in `accounts.json` (restoring the previous credential if saving fails).
7. `reopenDesktop`: Reopen Codex Desktop when installed; surface a dedicated non-fatal warning if reopen fails after activation.

### Workspace-switched logins

Codex Desktop can switch workspace inside one sign-in by relabelling `tokens.account_id` and minting an access token for the new workspace, without a new login. A fresh sign-in lands on the account's own workspace, so this is how secondary workspaces are reached, and such a login is saved as its own profile. It shares its sign-in and refresh token with the original workspace, though, and a Codex CLI without workspace routing that refreshes it gets an access token for the sign-in's own workspace (the ID token's `chatgpt_account_id`), so the profile silently reads and uses the wrong workspace.

`ParsedCredential` separates the two states:

- `isWorkspaceSwitchedCopy`: `tokens.account_id` differs from the ID token's `chatgpt_account_id`. Such a login is never written over a saved login unless that saved login is a switched copy of the same sign-in, and `saveCurrentCredential` refuses to overwrite a separate sign-in. When the only matching profile is a separate sign-in, Codex is left on an unmanaged login (`activeAccountID = nil`); only this collision (`activeLoginConflictsWithSavedSignIn`) produces the `workspaceSwitchedLogin` error on switch or Register Current Account.
- `hasRevertedWorkspace`: the access token's own `chatgpt_account_id` (when it is a readable JWT) differs from `tokens.account_id`. Reverted profiles are refused as switch targets before Desktop closes, excluded from quota polling and subscription renewal (their due auto-reset checkpoints are recorded as unread and no longer schedule refreshes), have their cached usage cleared, and are marked `workspaceReverted`. Choosing the workspace again in Codex while signed in to the original workspace mints a correct token, which credential sync saves back into the profile.

## 5. Isolated `codex app-server` Transport (`CodexClient`)

- Every child `codex app-server` runs with:
  - `-c cli_auth_credentials_store="file"`
  - `-c features.plugins=false`
  - `-c features.remote_plugin=false`
  - `-c features.apps=false`
  - `-c features.shell_snapshot=false`
- Login-shell environment resolution (`PATH`, `CODEX_CLI_PATH`) runs asynchronously off Swift's cooperative thread pool with a 5-second timeout and is cached for 5 minutes.
- On Windows, unless `CODEX_CLI_PATH` names a CLI (even plain `codex`), the CLI bundled with the installed Codex Desktop package (`OpenAI.Codex_2p2nqsd0c76g0`, `app\resources\codex.exe`, newest installed version first) wins over a `codex` on `PATH`. Desktop writes the logins the switcher saves, and a global npm `codex` can lag far behind it: older CLIs return no banked reset credits (`rateLimitResetCredits`) and no `workspaceRouting`, so every account's reset count showed as unknown. macOS keeps `PATH` first and falls back to the CLI inside the Desktop app bundle.
- Official `@openai/codex` npm wrappers (`bin/codex.js` and Windows `codex.cmd`) unwrap directly to their native vendor binary so process lifecycle management tracks the real `codex` process.
- Per-profile quota sessions (`UsageSession`) coalesce rapid UI reads, write a minimal `switcher-quota-model-catalog.json` inside the profile home (`-c model_catalog_json=...`, including legacy `ModelInfo` fields for older Codex CLIs and falling back without `-c model_catalog_json=...` if a CLI rejects the catalog schema on startup) so `app-server` avoids fetching remote model catalogs on startup, and expire after 90 seconds of inactivity so child processes exit cleanly between 5-minute background polls.
- Saved-profile RPCs (`readWeeklyUsage`, `readIdentity`, `refreshIdentity`, `consumeResetCredit`) strip inherited Codex/OpenAI credential and endpoint override environment variables via `CodexClient.profileEnvironment(_:)` so each child `app-server` authenticates strictly from its isolated `CODEX_HOME`. Identity parsing reads `workspaceRouting.chatgptAccountId` alongside legacy account ID fields and cross-checks local credential metadata; quota reads reject responses whose top-level `accountId` conflicts with the target workspace.

## 6. Live Subscription Refresh & Auto-Reset

- `LiveSubscriptionClient` queries `https://chatgpt.com/backend-api/subscriptions` for each profile after quota reads complete. On HTTP 401 for an inactive profile, `AccountController` runs a single isolated token renewal (`account/read` with `refreshToken: true`) with a 6-hour per-profile backoff; active Desktop credentials are never rotated in the background.
- `AutoReset` schedules reads at 10, 5, and 1 minute before expiring `codexRateLimits` credits, persists `reset_attempt` before calling `account/rateLimitResetCredit/consume`, verifies consumption via a follow-up usage read, and isolates transient failures per credit without disabling automation for other accounts.
