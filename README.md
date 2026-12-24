<div align="center">

<img src="resources/icon.png" alt="Knit Logo" width="76" />

# Knit

**面向多仓库工作流的原生桌面 Git 客户端**

[![Version](https://img.shields.io/badge/version-0.6.0-2563eb.svg)](https://github.com/zhimoe/knit/releases)
[![Platform](https://img.shields.io/badge/platform-macOS%20%7C%20Windows%20%7C%20Linux-475569.svg)](#打包与发布)
[![Nim](https://img.shields.io/badge/Nim-%3E%3D%202.4.0-ffe953.svg?logo=nim&logoColor=1f2937)](https://nim-lang.org/)
[![macOS & Linux CI](https://github.com/zhimoe/knit/actions/workflows/ci.yml/badge.svg)](.github/workflows/ci.yml)
[![Windows CI](https://github.com/zhimoe/knit/actions/workflows/windows.yml/badge.svg)](.github/workflows/windows.yml)

[功能概览](#功能概览) · [快速开始](#快速开始) · [安全机制](#安全机制与数据保护) · [快捷键](#快捷键) · [从源码构建](#从源码构建与验证) · [打包与发布](#打包与发布)

</div>

---

Knit 将多仓库状态总览、全历史提交审阅、细粒度变更暂存、三栏冲突解决与集成终端整合于同一桌面窗口。应用基于 Nim 原生宿主框架（[Nimi](https://github.com/zhimoe/nimi)）与系统原生 WebView 构建，兼顾原生启动性能与现代交互体验，支持 macOS、Windows 与 Linux。

![Knit 多仓库工作区](docs/assets/preview.png)

## 功能概览

| 视图 / 模块 | 核心能力 |
| --- | --- |
| **Log** | 提交拓扑图、按提交信息 / 作者 / 时间 / 路径 / Pickaxe 全历史筛选、范围比较、Blame 与 Reflog |
| **Changes** | 已暂存 / 未暂存分区视图，支持并排、统一及图片 Diff，行级与块级暂存、提交草稿、Amend 及提交并推送 |
| **分支管理** | 统一管理本地与远端分支、标签、Remotes、合并（Merge）、变基（Rebase）与工作树（Worktree） |
| **冲突处理** | 三栏合并编辑器、冲突块快速选边以及二进制文件冲突选边 |
| **Shelf 与 Console** | 补丁导出与导入、Stash 管理、安全快照回溯，以及完整的 Git 命令执行记录与耗时审计 |
| **内置终端** | 基于 xterm.js 的多标签集成终端，底层对接 POSIX PTY（macOS / Linux）与 Windows ConPTY |

<details>
<summary><strong>查看更多界面截图</strong></summary>

<br />

**变更暂存与 Diff（Changes）**
![Changes 视图](docs/assets/changes.png)

**分支与工作树管理（Branches）**
![分支管理视图](docs/assets/branches.png)

**三栏冲突合并（Merge）**
![冲突处理视图](docs/assets/merge.png)

**集成多标签终端（Terminal）**
![内置终端视图](docs/assets/terminal.png)

</details>

## 快速开始

### 运行前提

- 已安装 **Git**，并确保桌面应用可通过系统 `PATH` 找到可执行文件；如需指定特定路径，可配置环境变量 `KNIT_GIT`。
- 预构建安装包（macOS `.dmg`、Windows 便携版 / 可执行文件、Linux 压缩包及 `SHA256SUMS` 校验文件）可前往 [GitHub Releases](https://github.com/zhimoe/knit/releases) 获取，或参考下方[从源码构建](#从源码构建与验证)自行编译。

### 使用流程

1. **选择工作区根目录**：首次启动时指定代码根目录。Knit 默认向下扫描两层，直接兼容 `项目/仓库` 与 `项目/分组/仓库` 两种目录结构；也支持手动添加外部目录或独立仓库。
2. **审阅历史与提交变更**：在左侧边栏切换仓库，通过 **Log** 视图查看提交历史，在 **Changes** 视图管理工作区改动。勾选文件即可加入暂存区，执行提交前请核对当前分支与已暂存文件列表。
3. **同步远端状态**：检查远端分支进度或执行合并 / 变基前，建议先执行 **Fetch** 获取最新远端引用。
4. **终端会话提示**：切换仓库会自动关闭当前仓库的终端标签页，切换前请先结束或保存正在运行的终端任务。

## 安全机制与数据保护

> [!IMPORTANT]
> **版本状态说明（v0.6.0）**：macOS 本地构建、启动流程及常规 Git 回归测试均已通过验证。处理关键业务或重要本地工作区时，仍建议保留独立备份。

Knit 在执行破坏性或高风险 Git 操作时内置了多重保护机制：

- **操作前自动快照与中止保护**：高风险操作会先写入内部快照引用（`refs/knit`）。当快照引用写入失败，或硬重置（Hard Reset）将覆盖未跟踪路径时，Knit 会自动中止操作以避免不可逆的数据丢失。
- **高危删除显式确认**：确认对话框中明确标注为「直接删除」的路径不会生成快照，确认前请仔细核对路径范围。
- **受保护的强制推送**：强制推送默认使用 `--force-with-lease` 以降低覆盖他人提交的风险，并对 `main` / `master` 分支启用默认保护。
- **误操作排查与恢复**：若发生误操作，可依次通过客户端内置的 **Shelf** 视图、`git reflog` 以及 `git for-each-ref refs/knit` 检查历史状态与快照引用。

## 快捷键

| macOS | Windows / Linux | 功能说明 |
| --- | --- | --- |
| <kbd>⌘</kbd> + <kbd>P</kbd> | <kbd>Ctrl</kbd> + <kbd>P</kbd> | 聚焦并搜索仓库（侧栏收起时自动展开） |
| <kbd>⌘</kbd> + <kbd>F</kbd> | <kbd>Ctrl</kbd> + <kbd>F</kbd> | 在 Log 视图中聚焦提交信息搜索框 |
| <kbd>⌘</kbd> + <kbd>K</kbd> | <kbd>Ctrl</kbd> + <kbd>K</kbd> | 打开命令面板（Branch / Fetch / Pull / Rebase / Reset / Worktree / Force Push） |
| <kbd>⌘</kbd> + <kbd>1</kbd> – <kbd>4</kbd> | <kbd>Ctrl</kbd> + <kbd>1</kbd> – <kbd>4</kbd> | 切换 `Log` / `Changes` / `Console` / `Shelf` 视图 |
| <kbd>⌃</kbd> + <kbd>J</kbd> | <kbd>Ctrl</kbd> + <kbd>J</kbd> | 展开 / 收起底部集成终端 |
| <kbd>⌘</kbd> + <kbd>↵</kbd> | <kbd>Ctrl</kbd> + <kbd>↵</kbd> | 在提交输入框中直接执行提交 |
| <kbd>↑</kbd> / <kbd>↓</kbd> | <kbd>↑</kbd> / <kbd>↓</kbd> | 在 Log 提交列表中上下导航；在仓库搜索框中切换候选项（回车跳转） |
| <kbd>←</kbd> / <kbd>→</kbd> | <kbd>←</kbd> / <kbd>→</kbd> | 在全页面 Diff 视图中切换上 / 下一个文件 |
| <kbd>Alt</kbd> + <kbd>↑</kbd> / <kbd>↓</kbd> | <kbd>Alt</kbd> + <kbd>↑</kbd> / <kbd>↓</kbd> | 在 Diff 视图中跳转至上 / 下一处变更块 |
| <kbd>Esc</kbd> | <kbd>Esc</kbd> | 关闭当前全页面 Diff / Blame 视图、弹窗或气泡菜单 |

## 从源码构建与验证

### 环境要求

| 类别 | 要求说明 |
| --- | --- |
| **核心工具链** | Nim >= 2.4.0、C 编译工具链、Nimble、[Bun](https://bun.sh/)、Git |
| **脚本依赖** | Bash、Python 3（用于静态检查与冒烟测试脚本） |
| **平台 WebView 运行时** | macOS：系统内置 WKWebView；Windows：WebView2；Linux：WebKitGTK 等依赖详见 [CI 配置](.github/workflows/ci.yml) |
| **可选加速依赖** | `libgit2`（未安装时可通过 `-d:knitNoLibgit2` 仅使用 Git CLI 后端构建） |

> [!NOTE]
> 底层宿主框架 Nimi 已通过精确提交哈希锁定在 [`knit.nimble`](knit.nimble) 与 [`nimble.lock`](nimble.lock) 中，由 Nimble 自动拉取并隔离至缓存目录，不受同级开发目录修改影响。

### 本地构建与单元测试

在仓库根目录执行以下命令。构建与检查脚本会自动执行依赖安装与前端产物生成（`web/dist`）；若直接调用 `nim c`，请先执行一次 `nimble install -d && nimble setup` 以生成 `nimble.paths`。

```sh
# 1. 安装依赖并生成 Nimble 路径配置
nimble install -d
nimble setup

# 2. 运行全量静态检查、TypeScript 类型检查与前端构建
./scripts/check.sh

# 3. 编译并运行单元测试与发布版二进制
out=$(mktemp -d)
nim c -r --hints:off -d:knitNoLibgit2 -o:"$out/test" tests/test_all.nim
nim c -d:release -d:knitEmbedWeb -o:"$out/knit" src/main.nim

# 4. 运行基础冒烟启动验证（等待工作区扫描完成后输出首帧指标）
KNIT_DATA_DIR="$out/data" KNIT_SMOKE_OUT="$out/paint" "$out/knit" --smoke
cat "$out/paint"
```

直接执行 `"$out/knit"` 即可启动桌面客户端。

### 宿主故障恢复与 UI 回归测试

- **宿主全流程与故障注入测试**（需 Python 3）：
  ```sh
  sh scripts/test-smoke.sh "$out/knit"
  ```
  脚本会在隔离临时目录中依次验证空白启动、增量仓库扫描与异常容错处理。最后一次故障注入用例预期输出 `boot failed` 并在日志中记录启动失败。
- **前端离线布局调试**：开发 UI 时可直接打开离线夹具 [`web/test/harness.html`](web/test/harness.html) 检查页面布局，涉及真实仓库与系统调用的行为需在原生宿主内验证。
- **自动化 UI 回归测试**：
  ```sh
  bun scripts/ui-smoke.mjs
  # 或使用 Node.js 22+
  node scripts/ui-smoke.mjs
  ```
  该脚本会构建前端并通过本机 Headless Chrome / Edge / Chromium 驱动离线夹具，覆盖 Log、Changes、冲突合并、弹窗、终端、主题切换与窄屏布局，断言无运行时脚本异常或未实现的 IPC 调用。

  | 参数 / 环境变量 | 说明 |
  | --- | --- |
  | `--no-build` | 跳过前端构建，直接复用现有 `web/dist` 产物 |
  | `--shots <dir>` | 将各核心视图的回归截图保存至指定目录 |
  | `--headed` | 以可见浏览器窗口运行，便于交互调试 |
  | `CHROME_PATH` | 显式指定本机 Chrome / Edge / Chromium 可执行文件路径 |

## 打包与发布

### macOS 应用包与镜像

```sh
./scripts/check.sh
./scripts/build-macos-app.sh
```

构建完成后将在 `dist/` 目录生成 `dist/Knit.app` 与 `dist/Knit-macos-<arch>.dmg`（默认采用本地临时签名）。

### Windows 构建

**方式 A：在 macOS / Linux 上使用 Zig 交叉编译便携版**

```sh
./scripts/build-win-portable.sh amd64
```

生成产物：
- `dist/knit.exe`：单文件可执行程序（内嵌前端资源与 `WebView2Loader.dll`）
- `dist/knit-win64-portable/`：绿色免安装目录（包含 `knit.portable` 便携标记文件）
- `dist/knit-win64-portable.zip`：解压即用的便携压缩包

**方式 B：在 Windows 本机使用 MinGW-w64 构建（支持静态链接 `libgit2`）**

```powershell
powershell -ExecutionPolicy Bypass -File scripts/build-win.ps1
```

> [!TIP]
> **便携模式说明**：当可执行文件同级目录存在 `knit.portable` 标记文件时，配置与缓存数据将写入程序旁 `data/` 目录；单文件 `knit.exe` 默认将数据存储在系统用户目录。

### 维护者发版流程

1. **同步更新版本单一事实源（SSOT）**：统一修改以下文件中的版本号，并核对 [`web/package.json`](web/package.json)：
   - [`src/knit/env.nim`](src/knit/env.nim)
   - [`nimi.json`](nimi.json)
   - [`knit.nimble`](knit.nimble)
   - [`installer/knit.iss`](installer/knit.iss)
   - [`resources/knit.rc`](resources/knit.rc)
2. **本地校验版本一致性**（发新版时替换为目标标签）：
   ```sh
   ./scripts/check-version-tag.sh v0.6.0
   ```
3. **推送标签触发自动化发布**：推送指向 `main` 分支提交的 `v*` 标签后，[Release 工作流](.github/workflows/release.yml)将自动校验标签与 `main` 的祖先关系及版本一致性，待 macOS、Linux 与 Windows 全平台构建测试通过后，统一发布产物与 `SHA256SUMS`。具体构建矩阵与产物列表以工作流定义为准。

## 环境变量参考

| 变量名 | 用途 |
| --- | --- |
| `KNIT_GIT` | 显式指定 Knit 使用的 `git` 可执行文件路径 |
| `KNIT_DATA_DIR` | 指定配置、缓存与日志的数据存储目录 |
| `KNIT_SMOKE_OUT` | 冒烟测试模式（`--smoke`）下首帧指标的输出文件路径 |
| `CHROME_PATH` | 指定 `scripts/ui-smoke.mjs` 使用的浏览器可执行文件路径 |

## 相关文档

- [工程踩坑与防回归清单](docs/pitfalls.md)：记录 macOS / Windows 平台与核心模块的已知问题及规范，改动相关模块前请先对照查阅，提交前按清单自检。
- 工作流配置：[macOS & Linux CI](.github/workflows/ci.yml) · [Windows CI](.github/workflows/windows.yml) · [Release 发布流水线](.github/workflows/release.yml)
