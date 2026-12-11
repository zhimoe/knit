# 03 · 架构

## 1. 总体

```
┌─────────────────────── knit.exe (Nim, atomicArc) ─────────────────────────┐
│  main.nim (UI 线程窗口与 Shell.* 短调用)                                   │
│   ├─ nimi v0.8.0: 窗口 / WebView / nimi:// VFS / watch / dialog / log     │
│   ├─ env.nim / types.nim / store.nim / logger.nim / events.nim            │
│   ├─ index.nim    根目录扫描、仓库发现、dirMtimes 增量失效                 │
│   ├─ gitlib/      ffi.nim (全部 importc) + read.nim + diff_blame.nim      │
│   ├─ git/         runner + read_cli + write_cli + branch_remote + rebase  │
│   ├─ services/    common + repo / log_diff / stage_commit / branch / ...  │
│   ├─ terminal.nim PTY 会话生命周期、原始输入、输出事件                    │
│   └─ pty.nim      跨平台伪终端（POSIX forkpty / Windows ConPTY）          │
└───────────────▲───────────────────────────────────┬──────────────────────┘
                │ bindBackgroundService (JSON, ≤256KB)│ push 事件（分块）
┌───────────────┴───────────────────────────────────▼──────────────────────┐
│ WebView: nimi://app/index.html                                           │
│  web/src: state → render/ui-feedback/splitters → controllers/* → views/* │
│  web/src/styles/01..06-*.css (按序构建为 dist/styles/app.css)              │
└──────────────────────────────────────────────────────────────────────────┘
```

没有本地 HTTP 服务，没有额外进程（除内置终端 Shell 与 git CLI 子进程）。

## 2. 线程模型

| 线程 | 做什么 | 禁止 |
|---|---|---|
| UI 主线程 | nimi 事件循环、`bindService`、窗口操作 | 任何 git 调用、文件大读写 |
| 运行时 | `config.nims`：`--mm:atomicArc --threads:on` | 共享 `ref` 之外的可变全局不加锁访问 |
| IPC 工作池（nimi 内置 `SharedQueue`，有界） | 所有 `bindBackgroundService` 方法 | 触碰窗口/菜单/控件树 |
| 终端读线程（每个 PTY 会话一条，detached） | 阻塞读 PTY → `term:data`，退出后 `waitPty` + `closePty` | 触碰窗口/控件树 |
| git CLI 子进程 | 写操作 | 并发同仓库写 |

**同仓库串行化**：宿主维护 `Table[repoPath, seq[pending]]`，
写操作与 status 互斥（写期间 status 用陈旧值，写完后立即刷新一次）。
不同仓库并发上限 8（与工作池一致）。

**取消**：每个 `backgroundMethod` 的 `work` 在循环里检查 `context.isCancelled`；
CLI 子进程用 `--` 之外的超时兜底（fetch/push 默认 120 s，其余 30 s）。

## 3. IPC 契约

> nimi 的两种注册方式：
> `bindService`（UI 线程同步，短操作）与
> `bindBackgroundService(service, [backgroundMethod(...)])`（工作池，参数与返回都是 JSON 字符串）。

### 3.1 服务清单

| 服务.方法 | 线程 | 入参 | 返回 | 超时 |
|---|---|---|---|---|
| `Knit.ping` | UI | — | `{version}` | — |
| `Knit.getState` | UI | — | `{root, exclusions, selectedRepoId, lastScanAt}` | — |
| `Knit.setRoot` | UI | `{path}` | `{ok}` | — |
| `Knit.setExclusions` | UI | `{globs[], repos[]}` | `{ok}` | — |
| `Repo.scan` | 池 | `{root, extraRoots[], globs[], depth=2}` | `{repos: Repo[], scanned, skipped, ms}` | 60 s |
| `Repo.cached` | 池 | `{root}` | `{repos: Repo[]}`（index.json） | 5 s |
| `Repo.status` | 池 | `{paths?: string[], reason}` | `{repos: RepoStat[], ms}` | 30 s |
| `Repo.changes` | 池 | `{path}` | `{files: FileEntry[], opState, rebaseInProgress?, rebaseMsgNum?, rebaseEnd?, ms}` | 30 s |
| `Log.list` | 池 | `{path, limit=200, branch?, all?, filterPath?}` | `{commits: Commit[], ms}` | 20 s |
| `Log.files` | 池 | `{path, hash}` | `FileEntry[]` | 20 s |
| `Log.refs` | 池 | `{path}` | `{refs: Ref[]}` | 10 s |
| `Diff.commit` | 池 | `{path, hash, file, ignoreWhitespace?, contextLines?}` | `{diff: DiffFile}`（≤240KB，超出走 chunk） | 20 s |
| `Diff.workdir` | 池 | `{path, file, staged?, untracked?, ignoreWhitespace?, contextLines?}` | `{diff: DiffFile}` | 20 s |
| `Diff.context` | 池 | 同 workdir（`contextLines=500`） | `{diff: DiffFile}` | 20 s |
| `Diff.chunk` | 池 | `{token, index}` | `{index, count, chunk}` | 20 s |
| `Blame.file` | 池 | `{repoId, path, hash?}` | `{lines: BlameLine[]}` | 30 s |
| `Stage.hunk` | 池 | `{path, patch, reverse?}` | `{ok}` | 20 s |
| `Stage.files` | 池 | `{path, files[], staged: bool}` | `{ok}` | 20 s |
| `Stage.discard` | 池 | `{path, files[]}`（自动 stash 快照） | `{ok}` | 120 s |
| `Commit.create` | 池 | `{path, message, amend, push}` | `{hash, pushError?}` | 120 s |
| `Commit.cherryPick` / `revert` / `patch` | 池 | `{path, hash}` | `{ok}` / `{file}` | 120 s |
| `Merge.state` | 池 | `{path, file}` | `MergeState` | 20 s |
| `Merge.resolve` | 池 | `{path, file, resolved}` | `{ok}` | 20 s |
| `Shelf.list/save/apply/drop/stat/import` | 池 | `{path, …}` | `ShelfItem[]` / `{ok}` / `{text}` | 20–120 s |
| `Term.start` | 池（0 超时） | `{path, sessionId, cols, rows}` | `{sessionId, code}`（立即返回，输出走 `term:data`） | — |
| `Term.write` | 池 | `{sessionId, data}`（base64 原始字节） | `{ok}` | 5 s |
| `Term.resize` | 池 | `{sessionId, cols, rows}` | `{ok}` | 5 s |
| `Term.stop` | 池 | `{sessionId}` | `{ok}` | 5 s |
| `Git.console` | 池 | `{}` | `{commands: ConsoleEntry[]}` | 5 s |
| `Worktree.list` | 池 | `{path}` | `{worktrees: …}` | 10 s |
| `Editor.openFile` | UI | `{path, line?}` | `{ok}` | — |
| `External.openTemp` | 池 | `{path, hash, file}` | `{path}`（临时文件） | 20 s |

返回统一外壳：成功 `{ok:true, data}`，失败 `{ok:false, error:{kind, message, hint?}}`
（`kind` ∈ `notRepo | busy | auth | conflict | notFound | timeout | git | internal`）。

### 3.2 大载荷：分块协议

单次 IPC ≤ 256 KB（JSON 字符串实测 > 512 KB 时 UI 帧明显掉）。

```
第一块（内联，小 diff）：{hunks:[...]}                         // size ≤ 256KB
大 diff：
  Diff.commit → {token, size, truncated:true, preview:{hunks 前 40 行}}
  Diff.chunk  → {token, index} → string（≤ 200KB/块）
  前端逐块 append，全部到齐后替换 preview
```

- token 是宿主分配的临时键，指向 `%APPDATA%\knit\blobs\<token>.json`；
  超过 10 分钟或超过 50 个未使用自动清理。
- **禁止**把整份 diff 编码成一个字符串塞进 `data`。
- **禁止**在前端拼 patch 再回传超过 100 KB 的内容（逐块 stage 时按 hunk 传）。

### 3.3 事件推送（宿主 → 前端）

基于 nimi v0.8.0 的无 GC `queuePageEvent`（`core/pageevents.nim`）实时推送，无需轮询：

| 事件 | 机制 | 频率 |
|---|---|---|
| `repo:changed` | `queuePageEvent` → `window.nimi.on("repo:changed", ...)` | watch 触发（内置忽略与 150 ms 去抖），前端 500 ms 合批 |
| `git:command` | 同上，用于 Console 面板 | 每命令 1 条 |
| `term:started` | 会话就绪（shell 已注册） | 每会话 1 条 |
| `term:data` | PTY 原始字节，base64 | 流式 |
| `term:exit` | 会话退出（含 code / error） | 每会话 1 条 |

离线夹具（`web/test/harness.html`）同时兼容 `window.nimi.on` 与 `window.knitEvent`。

## 4. 启动时序（300 ms 预算）

```
0 ms     窗口创建，加载 nimi://app/index.html
20 ms    Knit.getState（UI 线程，读 state.json）
40 ms    store 读 index.json → 立即渲染侧栏（带陈旧徽标：灰点）
60 ms    Repo.scan（后台，默认深度 2；命中缓存 mtime 的目录跳过）
          → 发现新仓库则逐条推送 repo:found，前端增量插入
150 ms   Repo.status（8 路并行，先跑 selectedRepo，再跑其余）
300 ms   列表全部为实时状态，状态栏更新「最后刷新」
```

要点：
- **先缓存后实时**：不允许「等 git 扫完才画 UI」。
- `index.json` 里存 `{repoPath, gitDirMtime, lastCommitAt, branch, dirtyHint}`，
  打开时先用它渲染，`Repo.status` 回来再覆盖。
- 若 `index.json` 缺失（首次运行）→ 骨架屏 + 进度（状态栏显示已扫目录数）。

## 5. 缓存与失效

| 层 | 内容 | 失效条件 |
|---|---|---|
| L0 内存 | 当前仓库 log 前 200 条、当前文件 diff、refs | 切仓库 / watch 事件 / 显式刷新 |
| L1 磁盘 `index.json` | 仓库列表、每个仓库的 `lastCommitAt`/`branch`/`dirtyHint` | 每次 status 后写（原子替换） |
| L2 磁盘 `logs/<repoId>.json` | 该仓库最近 200 条提交（含 refs） | watcher 命中 `.git/refs/**` 或 HEAD |
| L3 `blobs/` | 分块 diff | TTL 10 min |

写入一律「临时文件 + rename」；不写 `.git` 之外的位置（除 `blobs`、`logs`）。

## 6. 文件监视

- `watch(root, fn)`（nimi 的 `ReadDirectoryChangesW` 封装）**每根目录一个**。
- 过滤：只关心 `HEAD`、`.git/refs/**`、`.git/index`、`.git/MERGE_HEAD`、工作区文件；
  忽略 `.git/objects/**`、`.git/logs/**`、`node_modules`、排除规则。
- 命中后：标记仓库脏 → 300 ms debounce → `Repo.status({paths:[该仓库]})`。
- 单次事件风暴上限：同一仓库 1 s 内最多触发 2 次 status。

## 7. 框架能力对齐状态（已升级至 nimi v0.8.0）

| 原问题 / 需求 | nimi v0.8.0 方案 | knit 当前状态 |
|---|---|---|
| 后台 IPC 通道在 ARC/ORC 下堆损坏（SIGSEGV） | `core/sharedqueue.nim` 替代旧式 `Channel`，修复 `loop.nim` 锁初始化竞态 | 已切回 `--mm:atomicArc --threads:on`，`scripts/repro_nimi_ipc.nim --smoke` 纳入 CI 回归 |
| 宿主 → 页面实时事件推送与流式/取消协议 | `queuePageEvent` / `window.nimi.on` / `window.nimi.stream` (`AbortSignal`) / `reportError` | 已移除 `Shell.pollEvents` 150 ms 轮询与手写共享内存环；Diff 切换接入 `AbortController` |
| 零释放内存 VFS 与运行时追加根（`/blobs`） | `embedAssets` + `newMemoryFileServer` + `files.mount("/blobs", ...)`，Windows WebView2 统一走 `WebResourceRequested` | 已移除 `web-bundle` 临时落盘，内嵌构建直接从内存提供三端一致的 `nimi://app/` 资源并挂载 `/blobs` |
| 桌面宿主标准库（路径/便携模式/原子写/编辑器/日志脱敏） | `nimi/paths`、`nimi/shell`、`nimi/log`、`WindowOptions.autosaveName` | `main.nim`、`store.nim`、`logger.nim` 已全面复用框架底座 |

## 8. 打包

```
dist/knit.exe                 （Nim 静态链 libgit2）
dist/WebView2Loader.dll
dist/resources/               （web/dist 的构建产物，由 nimi.json resources 复制）
```

- libgit2 用 **MinGW 静态库**（vcpkg triplet `x64-mingw-static`，或 msys2 `mingw-w64-x86_64-libgit2` 的 `.a`），
  依赖链：`libgit2 + libssh2 + mbedtls/zlib + pcre2`。与 nimi 用的同一个 gcc，禁止混 MSVC。
- exe 目标 ≤ 12 MB；超了先查是否误链了动态 CRT 或 debug 符号。
- `nimi.json` 的 `identifier` = `com.zhimoe.knit`，`slug` = `knit`。
- P1 安装器：Inno Setup 或 MSIX（exe + 开始菜单 + 文件关联暂不做）。

## 9. 日志与自诊断

- `%APPDATA%\knit\logs\knit.log`：滚动 5 个 × 2 MB。
- 级别由 `settings.json` 的 `logLevel`（`error|warn|info|debug`）。
- **禁止**记录：文件内容、diff 正文、token、完整 commit message（只记前 40 字符）。
- UI 的 Console 标签读宿主内存环形缓冲（500 条），不走日志文件。
