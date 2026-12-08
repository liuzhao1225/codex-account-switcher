## 中文

- **全链路性能大幅提速**：
  - **并发订阅刷新与 HTTP/2 连接复用**：多账号订阅查询改为并发执行并共享无 Cookie / 无缓存的持久化 HTTP/2 连接池，同时保持 401 续期安全隔离与退避策略，20 账号完整刷新提速约 16～20 倍。
  - **零分配解析与高效进程通信**：新增 UTF-8 JSON / Base64URL / ISO-8601 解析与格式化实现，RPC 管道改用单遍行泵、事件驱动退出等待与冷启动 login shell 合并，大幅降低冷启动、额度轮询和账号快照构建开销（20 账号冷启动提速约 12 倍，JWT 订阅快照读取提速超 180 倍）。
  - **双端 UI 与本地存储优化**：macOS 优化账号行等值比较、日期格式化缓存（响应系统时区与区域变化）及进度条绘制；Windows 优化内嵌运行时零拷贝流式校验（保留逐条目 SHA-256 校验）、强类型宿主命令序列化、进程退出事件等待、隐藏期间延迟渲染与安全描述符缓存。
- **安全性与边界加固**：在 macOS 非阻塞打开读取本地文件并前置 1 MiB 凭据大小限制，校验注册表账号 ID 唯一性，减少敏感凭据在内存中的不必要驻留，并保持所有凭据与注册表写入的持久化 `fsync` 原子替换语义。

## English

- **End-to-End Performance Overhaul**:
  - **Concurrent Subscription Refresh & HTTP/2 Connection Reuse**: Refreshes multi-account subscriptions concurrently over a shared ephemeral (zero-cookie, zero-cache) HTTP/2 session while preserving inactive-only 401 renewal isolation and backoff, speeding up 20-account refresh cycles by ~16–20×.
  - **Zero-Allocation Parsing & Fast Subprocess RPC**: Added direct UTF-8 JSON, Base64URL, and ISO-8601 parsing/formatting, single-pass line pumping, event-driven process exit waits, and coalesced login-shell discovery (~12× faster 20-account cold start, >180× faster JWT subscription snapshot reads).
  - **macOS & Windows UI and Storage Optimizations**: Cached locale/timezone-aware date formatters and streamlined row diffing and progress bar rendering on macOS; added zero-copy manifest streaming with per-entry SHA-256 verification, single-pass host command serialization, event-driven desktop exit waits, deferred off-screen rendering, and cached Windows private security descriptors.
- **Security & Edge-Case Hardening**: Enforced non-blocking regular-file reads and pre-allocation 1 MiB credential bounds on macOS, validated unique profile UUIDs when loading `accounts.json`, avoided keeping plaintext credential bytes cached in memory, and preserved durable atomic replacement for all credentials and registry files.
