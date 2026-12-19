## 中文

- **修复工作区切换登录覆盖其他账号与额度错报（PR #69）**：
  - 区分“工作区切换副本（`isWorkspaceSwitchedCopy`）”与“访问令牌已回退到原工作区（`hasRevertedWorkspace`）”，防止在 Codex Desktop 中切换工作区时覆盖同一邮箱下的独立登录账号；
  - 对共享同一登录的多个工作区配置自动同步轮换后的 refresh token，并拦截已回退工作区的账号切换与轮询，在 macOS 与 Windows 账号行中清晰提示“工作区不匹配，请在 Codex 中重新选择”；
  - Windows 端优先复用 Codex Desktop 内置 CLI（保留显式 `CODEX_CLI_PATH` 覆盖）。
- **修复 Antigravity 满额 100% 且无 `reset_time` 时模型组被过滤（PR #73，Fixes #71）**：
  - 当 Antigravity 账号部分或全部模型组处于满额 100% 尚未开启重置窗口（接口未返回 `reset_time`）时，macOS 与 Windows 端均正常展示对应模型组名称与 100% 进度条，仅省略右侧重置时间文本。
- **构建与发布流水线维护**：
  - macOS 构建与发布环境升级至 `macos-15`（Xcode 26）并优化 Windows 构建缓存。

## English

- **Fix workspace-switched logins overwriting or misreporting sibling accounts (PR #69)**:
  - Separates legitimate workspace-switched copies (`isWorkspaceSwitchedCopy`) from logins whose access token reverted to the sign-in's original workspace (`hasRevertedWorkspace`), preventing separate sign-ins under the same email from being overwritten.
  - Propagates rotated refresh tokens safely across profiles sharing one sign-in, excludes reverted accounts from switching/polling/auto-reset, and surfaces a clear "Wrong workspace: choose it again in Codex" indicator on both macOS and Windows.
  - Prefers Codex Desktop's bundled CLI on Windows while honoring explicit `CODEX_CLI_PATH`.
- **Fix Antigravity 100%-remaining quota groups without `reset_time` being dropped (PR #73, Fixes #71)**:
  - Preserves Antigravity quota groups when `reset_time` is omitted for unused 100% buckets and renders the group name and 100% progress bar cleanly on macOS and Windows without a reset timestamp.
- **CI & Release Infrastructure**:
  - Updated macOS CI/release workflows to `macos-15` (Xcode 26) and enabled Windows build caching.
