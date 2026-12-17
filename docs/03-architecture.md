# 桌面架构

## 1. 组件边界

Knit 在原生窗口内运行 TypeScript 和 DOM 界面。nimi 为 macOS、Windows、Linux 分别接入 WKWebView、WebView2、WebKitGTK。业务入口可从[前端模块表](../web/src/README.md)和[宿主模块表](../src/knit/README.md)定位。

```text
UI 事件 → controllers → api.ts → nimi IPC → Shell 或后台服务
  ↑                                          ↓
views ← render ← state ← 响应或事件 ← Git / 文件系统 / PTY
```

## 2. 线程和并发

[main.nim](../src/main.nim) 负责窗口、目录选择器、Shell 方法和监视器。Shell 路径包含配置读写。[services.nim](../src/knit/services.nim) 汇聚后台服务。[config.nims](../config.nims) 启用线程和 atomicArc。

- Repo.status 分批处理路径，最多使用 16 个状态工作线程。此数字只描述状态查询。
- 读取路径优先使用[原生 Git 读取层](04-git-layer.md#3-读取)：进程内解析 loose/pack 对象与引用，避免每个查询启动多个 `git` 进程；无法覆盖的仓库格式或查询自动回退 CLI。对象与提交元数据使用进程内只读缓存，pack 索引按 mtime/size 校验缓存。
- [common.nim](../src/knit/services/common.nim) 提供 64 把按仓库路径分配的写锁。不同路径可能共用一把锁，外部 Git 和终端不受它约束。多 worktree 共享引用时仍需处理 Git 自身的锁冲突。
- 前端共享状态，切仓及加载使用令牌或取消信号。切仓时 Log 与 Changes 并发加载；提交先取轻量文件列表并立即打开首个 diff，行统计随后异步合并；不可变提交文件列表和 diff 带容量上限缓存，写入或重新扫描后清空。异步回写前要检查当前仓库及请求，取消界面等待并不能保证已启动的 Git 写操作回滚。

## 3. IPC

### 3.1 请求与响应

从 [api.ts](../web/src/api.ts) 查方法名和参数，再到 [services](../src/knit/services/) 对应处理器核查。后台服务使用 JSON 成功或错误封装，见 [types.nim](../src/knit/types.nim)。调用 limited 的响应超过 250,000 字节会返回错误。仓库列表和文件列表等接口没有通用分块降级。

### 3.2 大 Diff

[log_diff_svc.nim](../src/knit/services/log_diff_svc.nim) 对不超过 240 KiB 的序列化 Diff 直接返回。更大的结果落盘，先返回令牌、块数及预览，预览目标为 200 行以内、估算 140 KiB。前端优先读取挂载的 `/blobs/<token>.json`，失败后通过 Diff.chunk 按固定偏移读取，每块名义大小 96 KiB，边界最多向后调整 3 字节。预览过大时省略预览行并保留令牌。

### 3.3 事件

[events.nim](../src/knit/events.nim) 发送页面事件。文件变更经 repo:changed 触发刷新。[终端](05-terminal.md) 以 sessionId 路由独立字节流。

## 4. 从启动到刷新

[main.ts](../web/src/main.ts) 初始化主题、布局和事件，读取 Shell 状态。未配置工作区时显示选择入口。扫描请求与缓存索引读取并行发起；有缓存时可先渲染并报告 ready，再应用扫描结果。无缓存时等待扫描，选中仓库排在状态刷新队列前面。重新扫描完成后先渲染仓库列表并选择仓库，仓库状态在后台批量刷新。冒烟模式即使有缓存也等待扫描完成，异常经 Shell.bootFailed 上报并非零退出。ready 不保证状态、提交和差异都已加载。

## 5. 缓存

[数据存储](06-data-model.md) 区分宿主索引、WebView 本地状态和 Git 仓库内的数据。宿主原生读取层缓存不可变的 Git 对象、提交元数据和 pack 索引，服务层按引用内容指纹/提交哈希缓存成功响应；前端缓存当前会话内按内容寻址的提交文件列表与 diff，在写入、重新扫描或历史变更事件后清空。诊断陈旧状态时先对照 Git，再检查扫描范围、缓存和刷新事件。

## 6. 文件监视

宿主监视配置的根目录，避免重复监视已被覆盖的子目录。启动监视失败会记录警告。排查时分别测试首次发现仓库与已知仓库内文件变化。

## 7. 维护边界

新增字段需同步 Nim 序列化、TS 类型、调用方和测试夹具。新增写操作需覆盖过期选择、部分失败和再次加载，尤其要核对界面显示的仓库与实际写入路径。

## 8. 构建

[web/build.mjs](../web/build.mjs) 打包脚本与样式到 web/dist。`-d:knitEmbedWeb` 将资源嵌入宿主，开发时可用 KNIT_WEB 指定磁盘目录。平台构建见 [CI](../.github/workflows/ci.yml)。

## 9. 诊断

Console 保留最近的命令记录。滚动日志由 [logger.nim](../src/knit/logger.nim) 写入。排查首帧可用 KNIT_SMOKE_OUT 指定上报文件，同时检查日志中的前端错误。
