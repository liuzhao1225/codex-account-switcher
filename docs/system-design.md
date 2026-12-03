# System Design

## 1. Core Operation

Codex Account Switcher manages multiple local authentication snapshots for Codex on macOS and Windows. Its primary operation is replacing the active credential in `CODEX_HOME` (`~/.codex/auth.json` on macOS, `%USERPROFILE%\.codex\auth.json` on Windows) atomically and safely.

## 2. Module Layout

```text
Sources/
├── SwitcherCore/             Cross-platform state, storage, switching, RPC, live subscription, auto-reset, L10n
├── SwitcherHost/             Typed single-pass JSON stdio bridge for Windows
├── SwitcherPlatform/         Win32 private ACLs, extended-length directory removal, atomic writes
└── CodexAccountSwitcher/     macOS SwiftUI UI in an AppKit status item/popover, Desktop controller, Sparkle updater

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

1. Validate target profile existence and preflight active registry state.
2. `closeDesktop`:
   - macOS requests graceful termination of `com.openai.codex` (`/Applications/Codex.app`) and waits up to 30s.
   - Windows terminates matched Codex Desktop process trees (`DesktopProcessTree`) while preserving independent CLI sessions.
   - If Codex Desktop is not installed, `closeDesktop` and `reopenDesktop` succeed as no-ops for CLI-only users.
3. `saveCurrentCredential`: Verify the live `auth.json` matches the expected active profile and copy it back into `accounts/<active-id>/auth.json`.
4. `activateTargetCredential`: Atomically install `accounts/<target-id>/auth.json` into `CODEX_HOME/auth.json`.
5. `verifyTargetIdentity`: Confirm the newly installed credential decodes to the target profile identity; otherwise restore the previous credential.
6. `commitActiveAccountID`: Persist the new `activeAccountID` and `lastUsedAt` in `accounts.json` (restoring the previous credential if saving fails).
7. `reopenDesktop`: Reopen Codex Desktop when installed; surface a dedicated non-fatal warning if reopen fails after activation.

The macOS UI sets `SwitchService.restartDesktop` to `false`, so switching back to a browser login also leaves Codex running and shows a manual restart reminder. The shared service default and Windows handoff remain unchanged.

## 5. Isolated `codex app-server` Transport (`CodexClient`)

- Every child `codex app-server` runs with:
  - `-c cli_auth_credentials_store="file"`
  - `-c features.plugins=false`
  - `-c features.remote_plugin=false`
  - `-c features.apps=false`
  - `-c features.shell_snapshot=false`
- Login-shell environment resolution (`PATH`, `CODEX_CLI_PATH`) runs asynchronously off Swift's cooperative thread pool with a 5-second timeout and is cached for 5 minutes.
- Official `@openai/codex` npm wrappers (`bin/codex.js` and Windows `codex.cmd`) unwrap directly to their native vendor binary so process lifecycle management tracks the real `codex` process.
- Per-profile quota sessions (`UsageSession`) coalesce rapid UI reads, write a minimal `switcher-quota-model-catalog.json` inside the profile home (`-c model_catalog_json=...`) so `app-server` avoids fetching remote model catalogs on startup, and expire after 90 seconds of inactivity so child processes exit cleanly between 5-minute background polls.
- Saved-profile RPCs (`readWeeklyUsage`, `readIdentity`, `refreshIdentity`, `consumeResetCredit`) strip inherited Codex/OpenAI credential and endpoint override environment variables via `CodexClient.profileEnvironment(_:)` so each child `app-server` authenticates strictly from its isolated `CODEX_HOME`.

## 6. Live Subscription Refresh & Auto-Reset

- `LiveSubscriptionClient` queries `https://chatgpt.com/backend-api/subscriptions` for each profile after quota reads complete. On HTTP 401 for an inactive profile, `AccountController` runs a single isolated token renewal (`account/read` with `refreshToken: true`) with a 6-hour per-profile backoff; active Desktop credentials are never rotated in the background.
- `AutoReset` schedules reads at 10, 5, and 1 minute before expiring `codexRateLimits` credits, persists `reset_attempt` before calling `account/rateLimitResetCredit/consume`, verifies consumption via a follow-up usage read, and isolates transient failures per credit without disabling automation for other accounts.

## 7. Mac Local Routing

`LocalRoutingCoordinator` manages the loopback `LocalRoutingServer`, manual Desktop restart reminders on mode, model-list, or format changes, and `AccountStore`'s private `routing-state.json`. Routing preserves the direct registry identity separately from the routed target. Credential synchronization never saves local routing credentials as an upstream login. `AppModel` displays the routed target and hides the direct account's status-bar quota while routing.

All macOS manual configurations enter routing through the normal account switch action. The editor has no model selection controls. Discovery preserves upstream order. `RoutedModelCatalog` creates a complete picker-visible catalog, and `AccountStore` installs its private file and root `model_catalog_json` selector together with routing credentials and state, rolling back all files on failure. A changed catalog requires a manual Desktop restart because Codex loads it at startup. Routing has no Desktop process controller and never closes or reopens Codex. The previous catalog selector is restored on exit; the generated file is removed. Old manual direct configurations and saved route baselines migrate to an official-login or signed-out fallback.

Each accepted HTTP/1.1 request snapshots its upstream. The authenticated `/v1/models` endpoint forwards the selected provider's model catalog, and Responses requests retain the model requested by Codex; the first-listed upstream model is the automatic fallback when the request omits one or carries a stale model absent from the current catalog. Legacy pinned models are ignored. Only `/v1/models`, `/v1/responses`, and native `/v1/responses/compact` are handled; arbitrary proxy destinations and ambiguous/chunked request framing are rejected. Responses are forwarded incrementally with downstream backpressure, bounded buffering, redirect blocking, cancellation, and idle timeouts. `ChatCompletionsBridge` maps Responses inputs to Chat messages/tools and reconstructs Responses JSON/SSE events, including text, reasoning summaries, tool arguments, usage, and incomplete status. Unsupported protocol semantics fail explicitly.

On ordinary exit, direct files are restored before recording suspended routing mode. Restart keeps the endpoint and local credential stable; direct edits made while suspended are adopted as the new restoration baseline. Active external edits block restoration. Recovery writes are private and individually atomic, with rollback on failure; interrupted writes are recovered only when files match known original/installed values.

## 8. Mac Official Login Recovery

Before leaving an active browser login for manual or routed credentials, AccountStore saves a private credential/configuration snapshot. Emergency recovery prefers the profile's latest matching saved credentials, falls back to the snapshot, privately backs up the replaced files, and restores credentials, baseline configuration, and registry identity with rollback on write failure. Manual profiles remain saved. The Mac UI leaves Desktop running, stops routing after successful restoration, and asks the user to restart Codex manually. It also offers a recovery button. Active manual identity/configuration failures and current-upstream 401/403 responses trigger recovery; obsolete in-flight upstream failures and local-token rejection do not. Direct network failures are not observed. Recovery requires a previously saved browser login and cannot renew revoked credentials.

## 9. Mac Menu Bar Window Ownership

`MenuBarController` owns an `NSStatusItem` and transient `NSPopover`. SwiftUI renders the status label and page contents; `NSHostingController.sizingOptions = [.preferredContentSize]` reports page-size changes to the native popover, including shrinkage after leaving a long page. The native window also has an opaque window background. This avoids relying on MenuBarExtra window sizing and on an opaque inner child to cover unused outer-window space. Regression tests show a real AppKit popover in light/dark appearance, cycle tall and short pages, check native window/content dimensions and opacity, and capture native view pixels.
