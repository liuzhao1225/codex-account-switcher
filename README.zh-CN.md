<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/account-switcher-logo-white.png">
    <img src="assets/account-switcher-logo.png" width="96" height="96" alt="Codex Account Switcher logo">
  </picture>
</p>

<h1 align="center">Codex Account Switcher</h1>

<p align="center">
  <strong>在 macOS 与 Windows 上轻松切换多个 Codex 账号。</strong><br>
  一次浏览器登录添加账号，随时一键确认切换，无需敲命令或手改配置文件。
</p>

<p align="center">
  <a href="https://github.com/amosnothing/codex-account-switcher/releases"><img alt="Release" src="https://img.shields.io/github/v/release/amosnothing/codex-account-switcher?sort=semver&label=release&color=2563eb"></a>
  <img alt="macOS 14 or later" src="https://img.shields.io/badge/macOS-14%2B-171513?logo=apple&logoColor=white">
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-arm64-171513">
  <img alt="Windows 10/11 x64" src="https://img.shields.io/badge/Windows-10%2F11%20x64-171513">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-171513"></a>
</p>

<p align="center">
  <a href="https://github.com/amosnothing/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-arm64.dmg"><b>免费下载 Mac 版</b></a> ·
  <a href="https://github.com/amosnothing/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-windows-x64.exe"><b>免费下载 Windows 版</b></a> ·
  <a href="https://amosnothing.github.io/codex-account-switcher/zh-CN/"><b>项目官网</b></a> ·
  <a href="https://github.com/amosnothing/codex-account-switcher/discussions"><b>交流讨论</b></a>
</p>

<p align="center">
  <a href="README.md">English</a> · 中文
</p>

![macOS 菜单栏原生 Codex Account Switcher 界面](assets/codex-account-switcher-hero.zh-CN.png)

<p align="center">由 <a href="https://liuzhao1225.github.io/codex-account-switcher/zh-CN/about/creator/">刘朝 Zhao Liu (GitHub: liuzhao1225)</a> 创建与维护 · <a href="https://x.com/liuzhao_666">X</a> · <a href="https://space.bilibili.com/1263732318">Bilibili</a></p>

Codex Account Switcher 是一款免费开源的 macOS 与 Windows 原生多账号切换工具。通过浏览器登录保存你的个人、工作或授权客户账号后，即可在 macOS 菜单栏或 Windows 系统托盘中查看额度并安全切换。

确认切换时，应用会关闭运行中的 Codex Desktop，原子替换 `~/.codex/auth.json` 并校验目标身份，随后重新启动 Codex Desktop；未安装 Codex Desktop 的纯 CLI 环境也能无感切换。所有账号数据仅保存在本机。

## 下载安装

前往 [GitHub 最新统一发布页](https://github.com/amosnothing/codex-account-switcher/releases/latest) 获取双端安装包与 SHA-256 校验值：

| 平台 | 系统要求 | 下载与安装 |
| --- | --- | --- |
| macOS | macOS 14+，Apple Silicon (arm64) | [下载签名公证 DMG](https://github.com/amosnothing/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-arm64.dmg)，打开后拖入“应用程序” |
| Windows | Windows 10/11，x64 | [下载便携版 EXE](https://github.com/amosnothing/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-windows-x64.exe) 直接运行，无需额外安装 .NET 或 Swift 运行时 |

## 核心功能

| 功能 | 说明 |
| --- | --- |
| **浏览器登录与一键登记** | 支持标准 Codex 浏览器登录添加新账号，或直接登记当前 `~/.codex/auth.json` 登录状态。 |
| **安全切号与自动回滚** | 依次完成关闭 Desktop、保存原凭证、原子写入目标凭证、核验身份与重开 Desktop（纯 CLI 用户直接切换凭证）；验证失败自动恢复原账号。 |
| **额度与重置次数展示** | 默认展示 7 天额度，可选开启精确 5 小时额度行，支持自定义状态栏/托盘显示窗口（5 小时或 7 天）、剩余 reset 次数与低额度本机提醒阈值。 |
| **双端实时订阅状态** | macOS 与 Windows 均支持从订阅服务刷新真实有效至日期、自动续费与欠费状态，并在非活动账号遇到 401 时安全续期令牌。 |
| **到期前自动消费 reset** | 可选开启自动化，在 `codexRateLimits` reset 到期前 10、5、1 分钟检查并自动消费，采用有界抗损坏的本地 `auto-reset.jsonl` 日志。 |
| **备注、排序与多语言** | 支持在“管理账号”中添加账号备注与拖拽调整顺序，macOS 支持选择 3 / 5 / 8 行可见账号；内置跟随系统、English、简体中文与 Italiano。 |

## 隐私与工程边界

- 本地数据保存在 macOS `~/Library/Application Support/Codex Account Switcher/`（目录 `0700`、文件 `0600`）与 Windows `%LOCALAPPDATA%\Codex Account Switcher\`（当前用户私有 ACL）。
- 所有 `codex app-server` 子进程均强制指定文件凭证（`cli_auth_credentials_store="file"`）并关闭后台插件/应用同步（`features.plugins=false`、`features.remote_plugin=false`、`features.apps=false`、`features.shell_snapshot=false`），不会污染系统钥匙串或在快照目录下载插件仓库。
- 配额会话空闲 90 秒后自动退出回收内存，在 5 分钟定时轮询之间不保留常驻僵尸进程。
- 无开发者自有代理服务器、无遥测上报、无第三方预测网站后台轮询。

## 本地开发

```bash
git clone https://github.com/amosnothing/codex-account-switcher.git
cd codex-account-switcher
./scripts/run-tests.sh
./scripts/package-local-app.sh
```

更多架构与发版说明见 [docs/README.md](docs/README.md)。

## 开源许可

基于 [MIT License](LICENSE) 开源。独立社区项目，与 OpenAI 无隶属或背书关系。

## 手动添加 API 配置

macOS 切换、编辑、恢复配置均不会自动关闭或重启 Codex；需重新加载配置时会提示手动重启。

在“管理账号 → 手动添加配置”填写配置名、API 地址 / 域名和 API 密钥，保存后从账号列表选择配置并确认切换。支持 OpenAI Responses 兼容服务；仅填写域名时使用 `https://域名/v1`，非标准路径请填写完整地址（例如 `https://example.com/api/v1`）。HTTP 地址也支持，适用于本地服务。配置名仅用于列表展示。macOS 手动配置统一使用本地路由，不再提供模型选择或模型 ID 输入。切换时自动获取当前 API 的模型列表，保持返回顺序，自动以第一个模型作为默认值；旧配置保存的固定模型不再用于路由。

模型查询使用 Bearer 密钥请求 OpenAI 兼容的 `/v1/models`；地址已有 `/v1`、`/v4` 等版本路径时追加 `/models`，并采用 cc-switch 的兼容路径回退顺序（仅遇到 404/405 时尝试下一地址）。兼容 `data[].id`、`models[].slug` / `id` 返回格式，支持取消、15 秒单次请求超时；模型列表保持上游顺序并去重。

手动配置右侧的铅笔会打开完整编辑器，可修改配置名、地址、密钥、接口格式与备注，无需删除重建。原值会回填，密钥保持遮蔽；保存保留原账号 ID、创建时间和排序。未启用的配置只更新保存内容；当前路由修改应用于新请求，模型列表或格式变化时提示手动重启 Codex。若编辑期间配置已被更新，会提示重新打开；保存失败会回滚。旧版直连配置会在启动时迁移到路由；退出路由时恢复原 Codex 登录或未登录状态，不再回退为手动 API 直连。

密钥仅保存在本机私有 `auth.json` 中；账号列表和 `accounts.json` 不包含密钥。添加操作不会改变当前账号。添加保存前，以及每次手动切换到该配置前（含本地路由），都会重新携带密钥请求模型列表，校验 API 地址的连通性与鉴权响应；失败、超时或取消时不保存、不切换，也不关闭 Desktop。该校验要求服务支持模型列表接口，不发送生成请求，不验证模型生成权限或可用额度。切换时更新 `auth.json` 和 `config.toml`，暂时替换根级 provider、登录方式、凭证存储和默认 profile 选择，保留其他设置；切回浏览器账号时恢复原始配置。手动配置不查询 ChatGPT 额度、订阅，也不参与自动 reset。

Windows 和旧版直连配置的原始配置及当前生效配置记录在本机私有 `manual-config-state.json`；macOS 路由状态与模型列表分别保存在 `routing-state.json`、`routing-model-catalog.json`。手动配置生效期间修改 `config.toml` 后，常规切换会保留无关设置、注释及用户修改的模型，仅恢复切换器覆盖的登录选择项并移除临时 provider；临时 provider 已被移除也可正常切换。若 provider 地址、认证方式或登录选择项发生冲突，切换仍会停止以保护修改；可使用下述 Codex 登录恢复功能备份并替换损坏配置。无法安全处理的复杂 provider 写法会明确报错，不会覆盖原配置。已有终端会话和显式命令行 / 环境变量覆盖仍遵循 Codex 自身的配置优先级。

## Mac 恢复 Codex 登录账号

“管理账号”中的“恢复到 Codex 登录账号”会恢复切入手动配置或路由前保存的浏览器登录凭证和配置，不会关闭或重启 Desktop，需手动重启 Codex 以加载恢复的配置；手动配置仍然保留。Switcher 检测到活动手动配置损坏、启动路由失败，或当前路由上游返回 401 / 403 时会尝试自动恢复。直连请求的网络错误无法由 Switcher 直接监测，可使用恢复按钮。

恢复需要本机已保存的有效 Codex 浏览器登录账号；凭证过期或被撤销仍可能需要重新登录。恢复前会在私有数据目录保存 `recovery-backup-*`，原始登录快照保存在 `official-account-recovery.json`，包含凭证，请勿分享。恢复后请新建会话，已有 CLI 需重启以读取配置。

## Mac 本地路由

手动配置可选择 Responses 或 Chat Completions 上游。添加配置后，从账号列表选择并确认切换即自动开始路由，也保留管理页的路由入口。无需在 Switcher 中选择模型。Switcher 将上游列表写为 Codex 的完整自定义模型目录，通过 `model_catalog_json` 替换内置列表；退出时恢复原配置及模型目录设置。路由转发当前上游支持的请求模型；旧会话携带其他域名的模型时，自动使用当前上游的第一个模型。请手动重启 Codex Desktop，让请求经过仅监听 `127.0.0.1` 的本机服务；真实上游密钥保留在 Switcher 的私有凭证文件中，Codex 仅持有随机生成的本机访问凭证。

路由中切换模型列表与接口格式都相同的服务会热切换上游，不中断进行中的请求。模型列表或接口格式变化时，会提示手动重启 Codex Desktop 以同步模型目录和兼容设置；已有 CLI 会话需要重启。Chat 路由会暂时关闭 Codex 内置联网搜索，支持文本、图片、函数和自定义工具、JSON 与 SSE 流式响应；不支持的 Responses 专有输入、服务端压缩或内置工具会明确报错。Responses 原生上游保持透传。转换路由的上下文缓存只存于内存，限制为 64 条 / 8 MiB；失效后需重发完整会话。

“回到直连”会恢复进入路由前的账号和配置。使用路由时须保持 Switcher 运行；正常退出会先恢复直连，随后下次启动自动接回路由。退出后已有 Codex 客户端需重启以读取直连地址。`routing-state.json` 是私有恢复文件，含原始凭证，不要分享。路由运行期间外部修改配置会阻止自动覆盖；Switcher 关闭期间的直连修改会在重开时保留。进程被强制结束后，可重新启动 Switcher 恢复路由，或在应用内回到直连。

此实现面向本机 Codex 的 Responses 请求，不是通用 HTTP 代理；请求体最大 32 MiB、并发最多 8 个，不开放局域网访问。不包含 cc-switch 的聚合、多应用转发或自动故障转移。
