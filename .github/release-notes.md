## 中文

- **新增 Antigravity CLI 多账号切换（macOS 与 Windows 双端同步）**：
  - 在现有账号列表与“管理账号”内按 **Codex** / **Antigravity** 分组展示，保留独立的当前激活账号、同组内拖拽排序与账号备注，互不干扰。
  - macOS 端通过系统钥匙串（`service="gemini"`、`account="antigravity"`）、Windows 端通过 Windows 凭据管理器（`gemini:antigravity`）读写 Antigravity CLI 全局凭据，并在存在 `~/.gemini/antigravity-cli/antigravity-oauth-token` 时保持同步；切换 Antigravity 账号时不会关闭或重启 Codex Desktop，验证失败自动回滚原凭据。
  - 支持在隔离临时目录内通过 `antigravity login` 直接完成 Google OAuth 浏览器登录添加新账号，并支持一键登记当前本机 Antigravity 登录；后台自动查询并展示 Gemini 与 Claude 额度（兼容 7 天与可选 5 小时视图）。
- **Codex CLI 0.177.x 兼容与稳定性增强**：
  - 兼容新版 Codex CLI 的 workspace 身份与仅 7 天额度方案展示，登录 Shell 探测失败时自动回退已知 `PATH`，优化 reset 缓存持久化并统一三语界面文案。

## English

- **Antigravity CLI Account Switching (macOS & Windows)**:
  - Displays saved **Codex** and **Antigravity** accounts in grouped sections within the same list and Manage Accounts view, with independent active states, within-group drag reordering, and account notes.
  - Switches the global Antigravity CLI credential via macOS Keychain (`service="gemini"`, `account="antigravity"`) and Windows Credential Manager (`gemini:antigravity`), keeping `~/.gemini/antigravity-cli/antigravity-oauth-token` synchronized when present. Switching Antigravity never closes or reopens Codex Desktop and automatically rolls back on verification failure.
  - Adds isolated Google OAuth loopback sign-in (`antigravity login`), one-click local login registration, and parallel Gemini & Claude quota polling (7-day default with optional 5-hour view).
- **Codex CLI 0.177.x Compatibility & Reliability**:
  - Hardens Codex CLI 0.177.x workspace identity parsing, weekly-only quota UX, reset cache persistence, login-shell `PATH` fallback, and unified EN / ZH / IT product copy.
