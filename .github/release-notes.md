## 中文

- **修复旧版 Codex CLI 实时额度不更新（#58）**：为额度轮询使用的本地模型目录 `switcher-quota-model-catalog.json` 补齐 `supports_parallel_tool_calls` 与 `supports_reasoning_summaries` 兼容字段，覆盖 Codex CLI `0.107.0`～最新版本；已安装 v0.2.2 的用户在首次刷新时会自动更新本地目录文件。
- **启动目录校验失败自动回退与进程通信加固**：当未来或自定义版本 Codex CLI 拒绝本地模型目录结构时，额度会话自动回退至不带 `-c model_catalog_json=...` 的标准模式并按可执行文件指纹跨账号共享；同时在 macOS 管道写端启用 `F_SETNOSIGPIPE` 并统一透传子进程 stderr 错误信息，避免子进程早退导致宿主异常终止。

## English

- **Fix Real-Time Quota Polling on Older Codex CLI Releases (#58)**: Added `supports_parallel_tool_calls` and `supports_reasoning_summaries` to the local `switcher-quota-model-catalog.json` used by quota polling sessions, restoring compatibility across Codex CLI `0.107.0` through current releases (existing v0.2.2 installations overwrite stale files automatically on first refresh).
- **Model-Catalog Rejection Fallback & Subprocess Hardening**: Automatically falls back to standard startup without `-c model_catalog_json=...` if a Codex CLI rejects the local catalog schema (shared across profiles per executable fingerprint), and enables `F_SETNOSIGPIPE` on macOS with unified stderr draining so early child exits surface diagnostics cleanly instead of terminating the host.
