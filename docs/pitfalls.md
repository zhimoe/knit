# 工程踩坑与防回归清单（Pitfalls & Lessons Learned）

本文档记录 `knit`（以及底层宿主框架 `nimi`）在 Windows / macOS 实机验证与全库审计中踩过的真实坑点。**后续改动相关模块前请先对照本清单，避免同类问题反复回归。**

---

## 1. Nimi 平台层与 Windows 系统调用

| # | 坑点 / 现象 | 根因 | 正确做法 | 涉及位置 |
|---|---|---|---|---|
| 1.1 | `Shell.pickRoot` 在 Windows 报错 `HRESULT 0x80070057`（`E_INVALIDARG`） | `settings.root` 内部规范化为 `/`（如 `C:/Users/...`），而 Win32 `SHCreateItemFromParsingName` 严格要求 `\` 反斜杠；且无效 `defaultPath` 直接中止了对话框 | 传入 Win32 API 前转为原生路径（`replace('/', '\\')`，`C:` 补 `\`）；`SHCreateItemFromParsingName`/`SetFolder` 失败时降级跳过而非 `goto done`；`directory = true` 时不设文件名 | `nimi/platform/windows/dialogs.{nim,c}`、`src/main.nim` |
| 1.2 | Windows 文件对话框报 `File filters must be extensions` | 传入 `@["*.patch", "*.diff"]` 含 `*` 被 Windows 过滤器校验拒绝 | 统一传纯扩展名 `@["patch", "diff"]`，并在 `nimi` 侧剥离前导 `*.` | `src/main.nim`、`nimi/platform/windows/dialogs.nim` |
| 1.3 | Windows 含空格/中文/`#`/`%` 路径无法在资源管理器定位或打开 | `explorer.exe` 将单个参数 `"/select,C:\My Dir\a"` 错误加引号；`rundll32 url.dll,FileProtocolHandler` 走 ANSI 且按 URL 解析会截断 `#`/`%` | 统一改用 Win32 `ShellExecuteW`（`explorer.exe` 参数为 `/select,"<winPath>"`） | `nimi/core/shell.nim` |
| 1.4 | Windows 下 `.cmd`/`.bat`（如 `code.cmd`）启动失败或含空格路径被截断 | `CreateProcessW` 不能直接执行 `.cmd`/`.bat`；直接用 `cmd /c` 传多段带引号参数时，`cmd.exe` 会剥掉首尾引号导致 `'C:\Users\Alice' is not recognized` | 检测 `.cmd`/`.bat` 后使用 `COMSPEC /d /s /c "\"<exe>\" \"<arg1>\" ..."` 配合 `poEvalCommand` 启动 | `nimi/core/shell.nim`、`src/knit/terminal.nim` |
| 1.5 | COM `RPC_E_CHANGED_MODE` 失败或弹窗落到主窗口后面 | 线程已以 MTA 初始化 COM 时 `CoInitializeEx` 返回 `RPC_E_CHANGED_MODE`；`GetActiveWindow()` 可能是子句柄或 `NULL` | 仅在 `SUCCEEDED(coHr)` 时调用 `CoUninitialize()`，放行 `RPC_E_CHANGED_MODE`；父句柄取 `GetAncestor(GetActiveWindow(), GA_ROOT)` | `nimi/platform/windows/dialogs.c` |
| 1.6 | `KNIT_DEV=1` 监视 `web/dist` 或路径含 `rebuild`/`redist` 时事件全部丢失 | `shouldIgnoreWatchPath` 对绝对路径全串匹配 `/dist/`，且 `endsWith("build")` 误杀 `rebuild` | 剥离 `watchRoot` 前缀后匹配相对路径，且后缀匹配必须带 `/` 边界 | `nimi/core/watch.nim` |
| 1.7 | Windows 10 切换深浅色标题栏不生效、WebView2 读取 `/blobs` 偶发 404 | `DwmSetWindowAttribute` 在可见窗口上需触发非客户区重绘；`CreateFileW` 缺 `FILE_SHARE_WRITE` 遇并发写入报共享冲突 | 成功后补 `SetWindowPos(..., SWP_FRAMECHANGED)`；`CreateFileW`/`ReOpenFile` 加上 `FILE_SHARE_WRITE` | `nimi/platform/windows/host.c`、`webview2/file_stream.c` |

---

## 2. Knit 后端（Nim / Git / IPC / 并发）

### 2.1 IPC 载荷与 UTF-8 安全
- **禁止用原始字节切片截断字符串**（如 `s[0 ..< N]`）：会劈断中文等多字节 UTF-8 字符，导致前端 `JSON.parse` 失败或日志乱码。一律使用 [types.nim](../src/knit/types.nim) 的 `truncateUtf8(s, maxBytes)`。
- **调用 limited 的响应上限为 250,000 字节**：
  - `Diff.chunk` 将 JSON 文本再包一层 JSON 字符串会触发二次转义膨胀（最高接近 2×），分块大小控制在 **96 KB** 且必须按 UTF-8 字符边界切分（[log_diff_svc.nim](../src/knit/services/log_diff_svc.nim)）。
  - `previewHunks` 除行数上限（200 行）外必须设**字节预算**（140 KB），首行也必须受限。
  - `Diff.commit`/`Diff.workdir`/`Diff.range`/`Diff.chunk` 以及 `Branch.pull`/`merge`/`rebase` 返回前统一经过 `limited()`。

### 2.2 锁、并发与进程生命周期
- **所有 `acquire(lock)` 必须配 `try ... finally: release(lock)`**：Windows 上杀毒软件/文件占用极易导致 `writeJsonAtomic` 抛异常，未配 `finally` 会造成 `indexLock` 永久死锁（[store.nim](../src/knit/store.nim)）。
- **终端必须用 PTY，不能用普通管道**：没有 TTY 时 shell 不打印提示符，行编辑、Ctrl-C、TUI 程序都会失效（看起来像“终端不可用”）。POSIX 用 `posix_openpt` + `fork`/`execve`，Windows 用 ConPTY。
- **PTY 输出必须按原始字节传输**：不要先 `decodeProcessOutput` 再分块——跨块的 UTF-8 字符、ANSI/OSC 序列会被破坏。宿主只做 base64，xterm.js 负责解码与终端状态机。
- **`PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE` 的 `lpValue` 是 HPCON 值本身**：`UpdateProcThreadAttribute(..., PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, lpValue, sizeof(HPCON), ...)` 必须传 `cast[pointer](hpc)`，而不是 `addr hpc`。传栈地址会让 Windows 把该地址当成伪控制台句柄，子进程直接以 `0xC0000142`（STATUS_DLL_INIT_FAILED）退出；EchoCon 样例和 hcsshim 都直接传句柄值。
- **ConPTY 子进程必须设 `STARTF_USESTDHANDLES` 且句柄留空**：宿主 stdout 被重定向时（CI runner、GUI 程序），不设该标志的子进程会按值继承父进程的标准句柄，输出直接写进宿主的 stdout，ConPTY 输出管道永远收不到数据。`STARTUPINFOEXW` 零初始化后设置 `dwFlags = STARTF_USESTDHANDLES`，`bInheritHandles` 保持 `FALSE`，子进程才会把标准句柄绑到伪控制台。
- **ConPTY 的 PTY 侧管道在 `CreateProcess` 之后关闭**：文档要求 `CreatePseudoConsole` → `CreateProcess`（带 pseudoconsole attribute）→ `CloseHandle(inputRead/outputWrite)`，以便会话结束时 I/O 能检测到 broken channel。EchoCon 在 `CreatePseudoConsole` 后立即关闭也可（ConPTY 内部会 dup），关键是不要关闭调用方保留的 `inputWrite`/`outputRead`。
- **ConPTY 子进程退出不会自动关闭输出管道**：`PeekNamedPipe` 在子进程退出后仍可能一直返回 0 数据，reader 线程永远读不到 EOF，`waitPty`/`closePty` 不会执行，Windows CI 会卡在终端测试直到超时。`readPty` 必须用 `WaitForSingleObject(processHandle, 0)` 观察子进程，退出后短暂 drain 再返回 `PtyEof`。
- **传给 `CreateProcessW` 的环境块必须按变量名（大小写不敏感）排序**：Windows 使用有序环境块；未排序的自定义环境块可能让子进程在 DLL 初始化阶段直接以 `0xC0000142`（STATUS_DLL_INIT_FAILED）退出。`buildEnvBlock` 必须先排序再序列化。
- **PTY 输入必须分块并串行发送**：`xterm.onData` 在大粘贴时会一次给出整段文本；直接发送会超过 256 KB 限制，且 nimi 工作池并发处理 `Term.write` 会打乱按键顺序。前端按 48 KB 分块，并在每个标签内用 Promise 链串行调用；`term:started` 之前的按键留在 `pendingInput`。
- **PTY 会话退出后必须 `waitpid`/`WaitForSingleObject` 回收**：只关闭 master/伪控制台不够，否则 macOS/Windows 会留下僵尸或泄漏句柄。
- **子进程句柄清理顺序**：退出前先在锁内从 `liveSessions` 删除 `sessionId`，再关闭 PTY/进程句柄；`Term.write`/`resize`/`stop` 也必须在同一把锁内调用 `PtyProcess`，否则会命中已被读线程 `deallocShared` 的指针。`stopPty` 只发信号并置 `closed`，**不能**关闭读线程正在 `select`/`ReadFile` 的 fd/管道句柄（[terminal.nim](../src/knit/terminal.nim)、[pty.nim](../src/knit/pty.nim)）。
- **detached 线程的 `Thread` 对象不能放在栈上**：Nim 的 `createThread` 把入口与参数存进 `Thread`，detach 后运行时仍会读它直到线程返回；`startWork` 返回后局部 `Thread` 析构会让读线程触发 SIGBUS。用 `allocShared0(sizeof(Thread[T]))` 分配并按进程生命周期保留（每个终端标签一个小槽），OS 在 detach 后自行回收线程栈。
- **未跟踪大文件必须先查 `getFileSize` 再 `readFile`**：避免工作区出现数百 MB 日志/压缩包时直接 OOM 或卡死（上限 2 MB，超限仅读前 8 KB 判二进制）。

### 2.3 路径安全、Windows 大小写与配置健壮性
- **IPC 写/删文件接口必须校验目录边界**：如 `Shelf.drop` / `Shelf.apply` 必须校验目标文件位于 `shelfDir(path)` 且后缀为 `.patch`/`.diff`（[shelf_worktree_svc.nim](../src/knit/services/shelf_worktree_svc.nim)）；`Shelf.import` 重名序号应插在扩展名之前（`stem-1.patch`），否则 `Shelf.list` 过滤扩展名时会“导入后消失”。
- **Windows 路径比较与盘符根目录**：
  - `normalizePath("C:/")` 必须保留 `C:/`（不能裁剪成相对盘符路径 `C:`）。
  - 缓存键/路径去重/日志脱敏在 Windows 上使用不区分大小写的 `pathKey()` 与 `isPathUnder()`（避免 `C:\` + `\` 拼出 `C:\\` 误拒合法写入）。
  - `buildSanitizedGitEnv` 在 Windows 使用 `modeCaseInsensitive`，防止 `Path`/`PATH` 重复键。
  - 用户输入的根目录（`setRoot`/`saveSettings`）先经 `expandUserPath` 展开 `~`。
- **JSON 解析防 `AssertionDefect` 与空数组回退**：
  - `settings.json` 等外部配置文件在遍历数组/对象前**必须**检查 `.kind == JArray` / `JObject`（`std/json` 的 `AssertionDefect` 不会被 `CatchableError` 捕获）。
  - `loadSettings` 区分“键不存在”与“用户主动保存了空数组 `[]`”，不能用 `if list.len > 0:` 覆盖默认值。
- **崩溃日志同样必须脱敏**：`writeKnitCrashLog`（含回退路径）必须经过 `redact()`，禁止明文写入仓库路径、用户主目录或 token。

### 2.4 Git 语义边界
- **中大型仓库 refs 匹配**：`for-each-ref` 禁止用 `%(objectname:short)` 与固定 7 位 `shortHash` 比对（`core.abbrev=auto` 会自动拉长到 8–12 位导致全部失配）；必须取完整 `%(objectname)` 并用 `%(if)%(*objectname)%(then)%(*objectname)%(else)%(objectname)%(end)` 解包 annotated tag。
- **0 提交（unborn HEAD）仓库**：`git restore --staged` 与 `git diff HEAD` 都会以 exit 128 失败；需先检测 `rev-parse --verify HEAD`，无 HEAD 时 unstage/discard 改用 `git rm --cached -f`，保存补丁改用 `git diff --cached --binary`，且无改动时不要提前落盘 0 字节 `.patch`。
- **libgit2 边界**：
  - `git rm --cached` 的文件同时带有 `GIT_STATUS_INDEX_DELETED` 和 `GIT_STATUS_WT_NEW`，处理 `WT_NEW` 后不可无条件 `continue` 吞掉 `INDEX_*` 状态。
  - `worktreesOfLib` 在当前路径本身是 linked worktree 时，必须通过 `detectWorktreeMeta().worktreeOf` 解析真实主仓库作为 `isMain: true`，防止重复列出。
  - `blameOfLib` 当 `hash == ""` 时 `git_blame_file` 针对 `HEAD`，读取源码文本必须与 `HEAD` 对齐，不能混读未提交工作区文件导致行号错位。
- **交互式 Rebase**：连续 `squash` 只触发一次 `GIT_EDITOR`，必须合并到同一个消息文件；`rebase --continue` 需复用 `workDir/msg-editor.sh` 而非硬编码 `GIT_EDITOR=true`。
- **增量扫描缓存**：目录 mtime 未变而复用 `prevSubdirs` 时，仍需对每个子目录复核 `isRepoDir(sub)`，否则在已有子目录里新执行 `git init` 会被缓存永久忽略。
- **`Repo.init` 拼接目录名**：判断目录是否已含目标名必须比对 `dir.lastPathPart != name`，禁止用 `not dir.endsWith(name)`（否则 `/a/foo` + `oo` 会误判跳过）。
- **局部暂存 patch 必须保留换行字节**：解析 diff 时不能只依赖 `splitLines()`（会丢掉 `\r`），也不能吞掉 `\ No newline at end of file`。`DiffRow.cr` / `DiffRow.noEol` 必须透传到前端并在重建 patch 时原样写出，否则 `git apply --cached` 对 CRLF / 无结尾换行文件直接报 `patch does not apply`；未跟踪文件还会被静默补上结尾换行（状态变成 `AM`）。
- **Rebase -i 计划必须排除 merge commit**：`git rebase -i` 的 todo 不接受 `pick <merge>`（报 `'pick' does not accept merge commits`）。`rebasePlan` 必须带 `--no-merges`，`rebaseStart` 再做一次批量 parent 过滤兜底，否则分支里只要有 merge，整个功能不可用。
- **Rebase 进行中的状态不是 `activeRepoOp`**：`MERGE_HEAD / CHERRY_PICK_HEAD / REVERT_HEAD` 都不覆盖 `.git/rebase-merge`。Changes 头部必须单独渲染 `state.rebaseState`（继续/跳过/中止），不能回退到“中止合并”（`git merge --abort` 会失败）。
- **refs/HEAD 变更要刷新 Log**：内置终端里 `git commit/checkout/pull` 只改 `.git/HEAD` 与 refs，工作区可能毫无变化。`repo:changed` 必须识别 `.git/HEAD`、`.git/refs/**`、`.git/rebase-*` 并重新加载 Log/diff，否则侧栏分支已变、Log 仍停在旧历史。
- **Rename 的暂存/放弃必须同时带 oldPath**：只传新路径会留下旧路径的 index 删除（`restore --staged b` 后变成 `D a` + `?? b`）。`Stage.files` / `Stage.discard` 对 `R/C` 条目必须同时传 `oldPath` 和 `path`。
- **冲突结果写回要沿用原文件换行**：三栏合并内部用 LF 行工作，`writeResolution` 必须检测原冲突文件的 CRLF / 结尾换行并还原，否则 Windows 上解决一次 CRLF 冲突会把整个文件重写成 LF。
- **跨平台静态检查必须覆盖 Linux/Windows 的 tests**：Linux 的 `Thread.sys` 是 distinct `SysThread`，不能直接传给 `pthread_detach`（需 cast）；Windows 下只用于 `when not defined(windows)` 分支的 import 会触发 `UnusedImport`。`check.sh` 已加入 `--os:linux/--os:windows tests/test_all.nim` 交叉检查，避免 CI 才发现。

---

## 3. Knit 前端（CSS / 布局 / 状态 / 交互）

### 3.1 CSS 布局与样式覆盖（截图回归核心教训）
- **CSS Grid 面板防跨栏溢出**：
  - 任何作为分栏子项的 `display: grid` 容器（如 `.log-pane`）**必须显式声明** `grid-template-columns: minmax(0, 1fr); min-width: 0; overflow: hidden;`；否则隐式 `auto` 轨道会被子项撑宽并直接绘制到右侧 `.details` 面板上方。
  - 水平分栏容器（如 `.content-area`）必须对用户拖拽保存的 `--details-w` 做上限钳制（`min(var(--details-w, ...), calc(100% - 285px))`），防止从宽屏切换到窄屏时溢出。
  - `.app` 禁止写死 `min-height: 720px`（125%/150% DPI 的 1080p 笔记本逻辑高度常小于 720px，会裁掉底部终端栏）。
- **新增 DOM 类名必须同步写 CSS**：
  - `01-base-shell-sidebar.css` 有全局 reset `input, textarea { border: 0; background: none; }`，任何未定义 `.field-input` 等样式的弹窗输入框都会变成无边框隐形文本。
  - Flex 容器（如 `.list-meta`、`.modal-head-text`）内放多行子元素时必须显式 `flex-direction: column`，防止横排挤压。
  - 复用小尺寸图标按钮类（如 `.diff-mode-btn` 固定 `26px` 宽）放中文文字时，必须增加修饰类放宽宽度（`width: auto; padding: 0 8px`）。
  - Blame 代码列 `.btx` 禁止设 `overflow: hidden`，否则外层 `.blamewrap` 永远无法横向滚动。

### 3.2 状态竞态、危险操作与反馈
- **切换仓库清理顺序**：必须先 `await resetTerminalTabs()`（逐标签读取 `sessionId` 后 `Term.stop`，再 `disposeAllTerminals`）再重建标签；若先清空 `tab.sessionId` 会永远发不出 `Term.stop` 造成 shell 进程泄漏。同时重置 `state.amend = false` / `state.noVerify = false`，并在所有异步 `await` 后校验 `token === repoLoad.token`。
- **“放弃更改”目标语义**：Changes 视图复选框语义是 `git add`（暂存），因此“放弃更改”必须以**当前选中文件**（或未暂存文件）为目标，绝不能把所有已暂存文件当作放弃目标。
- **错误提示不得被覆盖**：`submitCommit` 的 `catch` 中只能弹出一条合并后的错误 Toast（保留真实 Git/Hook stderr，并将错误 Toast 显示时长设为 4.8s）；`toast()` 必须渲染 `.toast-icon` 和 `.toast-text` 以触发红/绿/蓝样式。
- **宿主返回 `{ok: false}` 必须抛错**：`api.openFile` 与 `api.revealPath` 必须解析 JSON 并检查 `ok`，否则调用方的 `.catch()` 降级与报错永远不触发。
- **筛选与导航一致性**：
  - 提交搜索、作者筛选、时间筛选变更后必须同步 `loadCommitFiles()` 并 `openCommitDiff(first)`，防止右侧详情停留在旧提交或空白。
  - `↑`/`↓` 键盘导航与 `goto-parent` 必须退出 `state.compare` 双提交对比模式。
  - 命令面板中全局命令（`new-repo`、`settings`、`fetch-all`）必须在 `if (!repo) return;` 之前处理。
- **跨平台与细节**：
  - `shortPath`、`basenameOf`、`dirnameOf` 必须同时兼容 `/` 与 `\`。
  - `parseRef` 不能将所有含 `/` 的分支都判为 `remote`（否则 `feat/xxx` 本地分支会被错标为远端分支并被过滤）。
  - 行级 Diff 补丁 `buildLinesPatch` 需为新增(`A`)/删除(`D`)文件生成 `/dev/null` 补丁头；词级高亮 `renderHighlightedLine` 需遍历全部 `hl` 区间而非仅 `hl[0]`。
  - 右键菜单重新打开时必须先 `close()` 上一个实例，防止全局事件监听器泄漏。
  - 后台 `repo:changed` 刷新时若用户正在 Changes 中选择代码行，应跳过重刷避免清空选区。

### 3.3 UI 交互回归与冒烟测试

- **禁止跨组件复用泛化的 `data-*` 属性做点击目标**：Changes 的提交按钮（`data-commit="normal"|"push"`）和 Log 提交行（`data-commit="0"`）共用了 `data-commit`，全局点击委托里 `target.closest('[data-commit]')` 先命中提交行分支，`Number('normal')` 为 `NaN` 后直接 `return`，两个提交按钮的点击永远到不了 `button[data-commit]` 处理器；`querySelectorAll('[data-commit]')` 还会把 Log 行当成按钮去改 `disabled`。事件委托选择器必须限定组件作用域（`.commit-row[data-commit]`、`button[data-commit]`）或改用互不重叠的属性名；每个按钮至少有一个真实 click 冒烟断言（核对触发的 IPC/状态变化），不能只断言 `disabled` 或文本。
- **UI 重构删除 DOM 必须同步核对样式、入口与断言**：`4853571` 重排 Diff 工具栏时删掉了 `data-action="expand-diff"` 的全页展开按钮，但 `.diff-expand` 的 CSS 残留；冒烟测试点的是详情头部另一个同名 `expand-diff` 按钮，工具栏按钮消失不会被发现。删除或移动控件时同步清理 CSS、事件分支与测试引用，每个布局区域（详情头部、Changes 头部、Diff 工具栏）的入口各自保留存在 + 点击断言。
- **依赖字体/尺寸测量的组件不可在 `display:none` 容器中初始化**：xterm 6 的 DOM 渲染器在 `new Terminal().open()` 时通过隐藏测量元素计算字符宽；终端抽屉此前在挂载后才切到 `open`，`.collapsed .term-body { display: none }` 让测量元素 `offsetWidth = 0`，行容器被设置成 `letter-spacing = cellWidth - 0`（约 7px，字符间距翻倍），且展开或 `fit()` 不会重新计算。必须在挂载前让容器可见（或在可见后显式触发重测），并在冒烟中断言关键计算样式（如 `.xterm-rows` 的 `letter-spacing` 为 `normal` / `0px`）。
- **测试分层**：存在型/状态型断言只能证明元素渲染过，不能证明操作可用或布局正确；关键交互要断言“点击 → 副作用”，依赖尺寸/字体的视图要断言计算样式与面板尺寸。

---

## 4. 提交前防回归自检清单

按改动范围选择以下回归项。

1. **Windows 路径**：是否把 `/` 路径直接传给了 Win32 API？是否假设了路径大小写敏感或硬编码 `/` 分割？
2. **UTF-8 与响应大小**：有没有直接 `s[0 ..< N]` 截断？新 IPC 返回是否经过 `limited()`？
3. **锁与进程**：`acquire(...)` 是否都有 `try ... finally: release(...)`？异步切换仓库是否检查了 `repoLoad.token`？
4. **0 提交 / 无选中仓库**：空仓库（unborn HEAD）和未选中仓库时，新功能是否会报错或无响应？
5. **CSS 类名完整度**：新增的所有 `class="..."` 在 `web/src/styles/` 中是否都有对应样式，且在浅色/深色主题下清晰可读？删除或重命名 DOM/类名时是否同步清理了 CSS、事件处理器与冒烟断言？
6. **窄屏与分栏**：在 `1050×680` 下是否有跨栏溢出、文字裁切或底部被遮挡？
7. **门禁全绿**：`./scripts/check.sh`（含 `windows-amd64` 交叉检查）+ `nim c -r --hints:off tests/test_all.nim` + `bun scripts/ui-smoke.mjs --no-build` 全部通过。
8. **真实窗口冒烟**：按照 [README](../README.md) 重新构建并运行冒烟，检查退出码、首帧仓库数和启动错误。
9. **交互与布局回归**：每个可点击控件（尤其工具栏、提交区按钮）是否都有真实 click 冒烟断言并核对副作用，而不是只查 `disabled`/文本？依赖字体/尺寸的组件是否在可见容器中初始化，冒烟是否断言了关键计算样式（如 xterm 行容器 `letter-spacing`）？
