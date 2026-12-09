## 中文

- **原生支持 Intel Mac（Universal 通用安装包，macOS 14+）**：
  - macOS 发布包升级为 `Codex-Account-Switcher-macos-universal.dmg`，内含 `arm64`（Apple Silicon）与 `x86_64`（Intel）双架构原生二进制以及通用版 Sparkle 更新框架，经 Apple Developer ID 签名并公证，Apple Silicon 与 Intel Mac 用户均可直接安装并通过 Sparkle 应用内自动更新。
  - CI 与发布流程新增双架构打包、签名与 `lipo` 架构切片校验；更新源与官网构建脚本自动兼容历史 `macos-arm64.dmg` 与新版 `macos-universal.dmg` 资产，确保已有 macOS 用户的应用内更新与官网下载链接平滑过渡。

## English

- **Official Intel Mac Support (Universal macOS Build, macOS 14+)**:
  - macOS releases now ship as a single signed, Apple-notarized universal DMG (`Codex-Account-Switcher-macos-universal.dmg`) bundling native `arm64` (Apple Silicon) and `x86_64` (Intel) slices alongside universal Sparkle binaries, giving both Apple Silicon and Intel Macs full in-app auto-updates.
  - Added universal packaging and `lipo` slice verification to CI and release workflows, while keeping Sparkle feed and website release-link preparation compatible across historical `macos-arm64.dmg` and new `macos-universal.dmg` releases.
