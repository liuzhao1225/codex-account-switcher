# Local chat and project sync on macOS

This experimental feature lets you continue local Codex work when switching between saved logins on the same Mac. Use it only with accounts that may share the same conversations and project context. Continuing a chat may send its history to the active account. Auto Sync includes accounts added later.

## Manual sync

Finish running tasks before starting. Choose **Sync Chats** and confirm the restart. The switcher closes Codex Desktop, updates local metadata, then reopens Desktop. The result counts changes to chat ownership, project assignments and sidebar entries. One chat can contribute multiple changes.

![Sync Chats in the macOS menu](sync-menu.png)

## Automatic sync and recovery

**Auto Sync on Account Switch** is off by default. When enabled, it runs after the target Codex login has been verified and committed, before Desktop reopens. If sync fails, the new login remains active. Antigravity switches do not trigger sync.

![Auto Sync and Restore in Settings](sync-settings.png)

**Restore chats and projects** turns off Auto Sync after a successful restore. Keep the original accounts registered. The switcher uses `chat-sync/original-owners.json` and `chat-sync/project-changes.json` in the active Codex home. These files contain identifiers, not credentials or message bodies. They record original chat owners and the project links and order entries added during sync. Keep them private. This is a metadata undo log, not a full database backup.

## Scope and compatibility

- Reassigns unarchived threads with matching saved account and user IDs. This moves the local view between accounts. It does not create independent copies.
- Appends missing local project references to the target sidebar. Existing project assignments take precedence. For unassigned threads, explicit local assignments take priority over an unambiguous directory match. Explicitly projectless threads stay ungrouped.
- Preserves cloud project IDs and permissions. It does not transfer cloud conversations, upload files or create remote projects.
- Relies on internal Codex schemas in `state_5.sqlite` and `.codex-global-state.sqlite`. If the sidebar database is absent, only chat sync runs. If the account scope is ambiguous, project sync stops. New Desktop versions may change how these records are displayed.
