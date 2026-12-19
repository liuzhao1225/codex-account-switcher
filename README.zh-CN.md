<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/account-switcher-logo-white.png">
    <img src="assets/account-switcher-logo.png" width="96" height="96" alt="Codex Account Switcher logo">
  </picture>
</p>

<h1 align="center">Codex Account Switcher</h1>

<p align="center">
  <strong>在 macOS 与 Windows 上轻松切换多个 Codex 与 Antigravity 账号。</strong><br>
  一次浏览器登录添加账号，随时一键确认切换，无需敲命令或手改配置文件。
</p>

<p align="center">
  <a href="https://github.com/liuzhao1225/codex-account-switcher/releases"><img alt="Release" src="https://img.shields.io/github/v/release/liuzhao1225/codex-account-switcher?sort=semver&label=release&color=2563eb"></a>
  <img alt="macOS 14 or later" src="https://img.shields.io/badge/macOS-14%2B-171513?logo=apple&logoColor=white">
  <img alt="macOS Universal (Apple Silicon & Intel)" src="https://img.shields.io/badge/macOS-Universal%20(arm64%20%2B%20x86__64)-171513">
  <img alt="Windows 10/11 x64" src="https://img.shields.io/badge/Windows-10%2F11%20x64-171513">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-171513"></a>
</p>

<p align="center">
  <a href="https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-universal.dmg"><b>免费下载 Mac 版</b></a> ·
  <a href="https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-windows-x64.exe"><b>免费下载 Windows 版</b></a> ·
  <a href="https://liuzhao1225.github.io/codex-account-switcher/zh-CN/"><b>项目官网</b></a> ·
  <a href="https://github.com/liuzhao1225/codex-account-switcher/discussions"><b>交流讨论</b></a>
</p>

<p align="center">
  <a href="README.md">English</a> · 中文
</p>

![macOS 菜单栏原生 Codex Account Switcher 界面](assets/codex-account-switcher-hero.zh-CN.png)

<p align="center">由 <a href="https://liuzhao1225.github.io/codex-account-switcher/zh-CN/about/creator/">刘朝 Zhao Liu (GitHub: liuzhao1225)</a> 创建与维护 · <a href="https://x.com/liuzhao_666">X</a> · <a href="https://space.bilibili.com/1263732318">Bilibili</a></p>

Codex Account Switcher 是一款免费开源的 macOS 与 Windows 原生多账号切换工具。通过浏览器登录保存你的 Codex 与 Antigravity CLI 账号后，即可在 macOS 菜单栏或 Windows 系统托盘中分组查看额度并安全切换。

切换 Codex 账号时，应用会关闭运行中的 Codex Desktop，原子替换 `~/.codex/auth.json` 并校验目标身份，随后重新启动 Codex Desktop（纯 CLI 环境无感切换）；切换 Antigravity 账号时，直接更新系统钥匙串 / Windows 凭据管理器中的 Antigravity CLI 凭据（存在回退文件 `~/.gemini/antigravity-cli/antigravity-oauth-token` 时同步更新），不影响 Codex Desktop。所有账号数据仅保存在本机。

## 下载安装

前往 [GitHub 最新统一发布页](https://github.com/liuzhao1225/codex-account-switcher/releases/latest) 获取双端安装包与 SHA-256 校验值：

| 平台 | 系统要求 | 下载与安装 |
| --- | --- | --- |
| macOS | macOS 14+，Apple Silicon 与 Intel（`arm64` + `x86_64`） | [下载签名公证 DMG](https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-universal.dmg)，打开后拖入“应用程序” |
| Windows | Windows 10/11，x64 | [下载便携版 EXE](https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-windows-x64.exe) 直接运行，无需额外安装 .NET 或 Swift 运行时 |

## 核心功能

| 功能 | 说明 |
| --- | --- |
| **浏览器登录与一键登记** | 支持 Codex 与 Antigravity 的隔离浏览器登录添加新账号，或直接登记当前 `~/.codex/auth.json` 与 Antigravity CLI 钥匙串登录状态。 |
| **安全切号与自动回滚** | Codex 切换依次完成关闭 Desktop、保存原凭据、原子写入目标凭据、核验身份与重开 Desktop（纯 CLI 用户直接切换）；Antigravity 切换直接更新系统钥匙串 / Windows 凭据管理器且不影响 Codex Desktop；核验失败自动恢复原账号。 |
| **额度与重置次数展示** | 默认展示 7 天额度（Antigravity 分组展示 Gemini 与 Claude 额度），可选开启精确 5 小时额度行（对无 5 小时窗口的方案自动回退显示 7 天额度），支持自定义状态栏/托盘显示窗口（5 小时或 7 天）、Codex 剩余 reset 次数、Codex 返回的点数余额与低额度本机提醒阈值。 |
| **双端实时订阅状态** | macOS 与 Windows 均支持刷新 Codex 真实有效至日期、自动续费与欠费状态，并在非活动账号遇到 401 时安全续期令牌。 |
| **到期前自动消费 reset** | 可选开启自动化，在 Codex `codexRateLimits` reset 到期前 10、5、1 分钟检查并自动消费，采用有界抗损坏的本地 `auto-reset.jsonl` 日志。 |
| **分组展示、备注与多语言** | 在同一列表内按 Codex / Antigravity 分组展示，支持账号备注、同组内拖拽排序，macOS 支持选择 3 / 5 / 8 行可见账号；内置跟随系统、English、简体中文与 Italiano。 |

## 隐私与工程边界

- 本地数据保存在 macOS `~/Library/Application Support/Codex Account Switcher/`（目录 `0700`、文件 `0600`）与 Windows `%LOCALAPPDATA%\Codex Account Switcher\`（当前用户私有 ACL）。
- 所有 `codex app-server` 子进程均强制指定文件凭据（`cli_auth_credentials_store="file"`）并关闭后台插件/应用同步（`features.plugins=false`、`features.remote_plugin=false`、`features.apps=false`、`features.shell_snapshot=false`），不会污染系统钥匙串或在快照目录下载插件仓库。
- Antigravity 登录（`antigravity login`）与额度查询（`antigravity usage --json`）均在隔离临时 `HOME` 中以 `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` 和 `AGY_UNIFIED_LOGIN=0` 运行，不干扰当前活跃的系统钥匙串凭据。
- Codex 配额会话空闲 90 秒后自动退出回收内存，在 5 分钟定时轮询之间不保留常驻僵尸进程。
- 无开发者自有代理服务器、无遥测上报、无第三方预测网站后台轮询。

## 本地开发

```bash
git clone https://github.com/liuzhao1225/codex-account-switcher.git
cd codex-account-switcher
./scripts/run-tests.sh
./scripts/package-local-app.sh
```

更多架构与发版说明见 [docs/README.md](docs/README.md)。

## 开源许可

基于 [MIT License](LICENSE) 开源。独立社区项目，与 OpenAI 及 Google 无隶属或背书关系。
