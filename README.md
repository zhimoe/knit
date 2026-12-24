# Knit

Knit 是多仓库 Git 桌面客户端。选择一个代码目录，即可在同一窗口查看各仓库状态、审阅提交、暂存改动、处理冲突和使用终端。

**0.6.0 使用建议**　macOS 本地构建、启动和常规 Git 测试已通过。快照引用写入失败或硬重置会覆盖未跟踪路径时，Knit 会中止操作；确认框标为“直接删除”的路径没有快照。强推使用 `--force-with-lease` 并默认保护 `main` / `master`。重要工作区请保留独立备份，误操作后先检查 Shelf、`git reflog` 与 `git for-each-ref refs/knit`。

![Knit 多仓库工作区](docs/assets/preview.png)

## 首次使用

1. 安装 Git，确保桌面程序可以找到它，必要时用 `KNIT_GIT` 指定可执行文件。
2. 首次启动选择工作区根目录。默认扫描两层，覆盖 `项目/仓库` 和 `项目/分组/仓库` 两种布局。也可手动添加其他目录或仓库。
3. 选择仓库，在 Log 查看历史，在 Changes 查看工作区。勾选文件即暂存，提交前核对已暂存区和当前分支。
4. 查看远端进度前先 Fetch。切换仓库会关闭当前终端标签，请先处理仍在运行的任务。

| 视图 | 主要功能 |
|---|---|
| Log | 提交图、提交信息 / 作者 / 时间 / 路径 / Pickaxe 全历史筛选、范围比较、Blame、Reflog |
| [Changes](docs/assets/changes.png) | 已暂存 / 未暂存分区，并排、统一及图片 Diff，行和块暂存、草稿、Amend、提交并推送 |
| [分支管理](docs/assets/branches.png) | 分支、标签、远端、合并、变基和工作树 |
| [冲突处理](docs/assets/merge.png) | 三栏编辑、冲突块选择和二进制文件选边 |
| Shelf 和 Console | 补丁、stash、可用快照、Git 命令和耗时 |
| [终端](docs/assets/terminal.png) | xterm.js、多标签、POSIX PTY 或 Windows ConPTY |

## 本地构建和验证

准备 Nim 2.x、C 编译工具链、[Bun](https://bun.sh/)、Git 和 Nimble。Nimi 以精确提交固定在 `knit.nimble` 与 `nimble.lock` 中，由 Nimble 自动拉取；检查脚本还需要 Bash 和 Python 3。macOS 使用 WKWebView，Windows 需要 WebView2，Linux 依赖见 [CI](.github/workflows/ci.yml)。libgit2 可选。

在仓库根目录执行以下命令。脚本会自动运行 `nimble install -d` 与 `nimble setup`；直接运行 `nim c` 前需先执行一次这两条命令以生成 `nimble.paths`。检查脚本会安装前端依赖并生成 web/dist。

```sh
nimble install -d
nimble setup
./scripts/check.sh
out=$(mktemp -d)
nim c -r --hints:off -d:knitNoLibgit2 -o:"$out/test" tests/test_all.nim
nim c -d:release -d:knitEmbedWeb -o:"$out/knit" src/main.nim
KNIT_DATA_DIR="$out/data" KNIT_SMOKE_OUT="$out/paint" "$out/knit" --smoke
cat "$out/paint"
```

运行 `"$out/knit"` 可正常打开客户端。冒烟模式等待已配置的工作区完成扫描。运行 `sh scripts/test-smoke.sh "$out/knit"` 可在临时目录验证正常启动及故障处理，需要 Python 3。脚本最后一次启动预期会显示 boot failed。开发界面时可用[离线夹具](web/test/harness.html)检查布局，真实 Git 行为需在宿主内验证。

界面回归可运行 `bun scripts/ui-smoke.mjs`（或 Node 22+ 的 `node scripts/ui-smoke.mjs`）：脚本会先构建前端，再用本机 headless Chrome / Edge 驱动离线夹具，覆盖 Log、Changes、冲突合并、弹窗、终端、主题与窄屏布局，并断言没有脚本错误或未实现的 IPC 调用。需要本机安装 Chrome / Edge / Chromium（可用 `CHROME_PATH` 指定）；`--no-build` 复用已有 `web/dist`，`--shots <dir>` 保存各界面截图，`--headed` 可在可见窗口中调试。

## 文档

- [工程踩坑与防回归清单](docs/pitfalls.md)：改动相关模块前先对照，提交前按清单自检。

## 打包与发布

### macOS 发布版

Nimi 依赖的提交固定在 `knit.nimble` 与 `nimble.lock` 中，并由 Nimble 缓存目录隔离，不受同级开发目录修改影响。构建脚本会自动准备依赖。

```sh
./scripts/check.sh
./scripts/build-macos-app.sh
```

产物为 `dist/Knit.app` 和 `dist/Knit-macos-<arch>.dmg`。脚本采用本地临时签名。

### Windows 免安装构建

**方式 A：在 macOS / Linux 上使用 Zig 一键交叉编译绿色免安装版**

```sh
./scripts/build-win-portable.sh amd64
# 产物：
#   dist/knit.exe                  (单文件，内嵌前端与 WebView2Loader.dll)
#   dist/knit-win64-portable/      (绿色目录，含 knit.portable 便携标记)
#   dist/knit-win64-portable.zip   (解压即用压缩包)
```

**方式 B：在 Windows 本机使用 MinGW-w64 构建（支持静态链接 libgit2）**

```powershell
powershell -ExecutionPolicy Bypass -File scripts/build-win.ps1
```

便携目录通过 `knit.portable` 标记启用：目录内数据写入程序旁 `data/`；单文件 exe 的数据写入系统用户目录。

### 维护者发版

同步更新 src/knit/env.nim、nimi.json、knit.nimble、installer/knit.iss、resources/knit.rc 中的版本号，并核对 web/package.json。用 `./scripts/check-version-tag.sh v0.6.0` 校验当前版本，发新版时替换为目标版本。

[发布工作流](.github/workflows/release.yml) 检查 tag 与 main 的祖先关系和版本一致性，等待 macOS、Linux 和 Windows 构建任务成功后发布产物与 SHA256SUMS。具体测试和产物以工作流定义为准。

## 快捷键

| 快捷键 | 功能 |
| --- | --- |
| `⌘P` / `Ctrl+P` | 聚焦并搜索仓库（收起侧栏时自动展开） |
| `⌘F` / `Ctrl+F` | 在 Log 视图中聚焦提交信息搜索框 |
| `⌘K` / `Ctrl+K` | 打开命令面板（分支 / Fetch / Pull / Rebase / Reset / Worktree / Force Push） |
| `⌘1` – `⌘4` / `Ctrl+1` – `4` | 切换 `Log` / `Changes` / `Console` / `Shelf` 视图 |
| `⌃J` / `Ctrl+J` | 展开 / 收起底部终端 |
| `⌘↵` / `Ctrl+↵` | 在提交框中执行提交 |
| `↑` / `↓` | 在 Log 提交列表中上下导航；在仓库搜索框中切换候选仓库（回车跳转） |
| `←` / `→` | 在全页面 Diff 中切换上 / 下一个文件 |
| `Alt+↑` / `Alt+↓` | 在 Diff 中跳到上 / 下一处变化 |
| `Esc` | 退出全页面 Diff / Blame / 弹窗 / 气泡 |
