## 中文

- **账号管理与提醒增强**：macOS 与 Windows 双端新增账号备注编辑、弹窗可见行数密度调节，以及低额度提醒阈值配置，便于快速区分多账号与及时切换。
- **macOS 与 Windows 应用图标规范化**：重制符合 macOS 11+ 设计规范的 `824×824` 居中连续圆角透明底板图标（移除不透明白底外框），同步优化 Windows `app.ico` 透明外角与任务栏比例，兼顾深浅色主题清晰度（#57）。
- **macOS 更新弹窗聚焦修复**：修复从菜单栏主动触发 Sparkle 检查或安装更新时弹窗容易被遮挡的问题，同时保持后台定时提醒不抢占焦点。
- **额度轮询与稳定性加固**：改为使用本地模型目录进行额度轮询（修复 Windows 原子写入），合并多项并发、安全、进程管理及更新源 CLI 修复。

## English

- **Account Management & Low-Usage Reminders**: Added account notes, configurable popover row density, and low-usage reminder thresholds across macOS and Windows.
- **macOS 11+ & Windows App Icon Refresh**: Regenerated the macOS app icon with a transparent outer canvas and Apple's centered `824×824` continuous squircle proportions, and updated Windows `app.ico` with transparent corners and balanced taskbar sizing for both light and dark themes (#57).
- **macOS Sparkle Update Window Focus**: Fixed user-initiated Sparkle update checks and install dialogs opening behind other windows from the menu bar app, while keeping background gentle reminders non-intrusive.
- **Quota Polling & Hardening**: Switched quota polling to a local model catalog with atomic writes on Windows, plus security, concurrency, process-handling, and update-feed CLI fixes.
