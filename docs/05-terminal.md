# 05 · 内置终端

> 底部抽屉提供一个真正的 PTY 终端：在选中仓库的工作区启动用户配置的 shell，
> 前端用 xterm.js 直接渲染并接收键盘输入。**不接入任何 AI agent / Pi / Codex 功能。**

## 1. 后端

- **POSIX**：`posix_openpt` + `fork` + `setsid` + `execve`，子进程通过
  `/dev/ttys*` 获得控制终端；支持 `TIOCSWINSZ` 动态改窗口大小。
- **Windows**：ConPTY（`CreatePseudoConsole`，Windows 10 1809+），通过
  `PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE` 启动 shell。
- 实现位于 [pty.nim](../src/knit/pty.nim) 与 [terminal.nim](../src/knit/terminal.nim)。

## 2. 数据流

```
Term.start {path, sessionId, cols, rows}
  → startPty(shell, args, cwd=repo, env)
  → PTY 输出原始字节 → base64 → 事件 term:data {sessionId, data}
  → 进程退出 → term:exit {sessionId, code}

前端 xterm.onData → UTF-8 bytes → base64 → Term.write {sessionId, data}
xterm.onResize → Term.resize {sessionId, cols, rows} → ioctl/ResizePseudoConsole
Term.stop → SIGKILL 进程组或 TerminateProcess，读线程 `waitPty` 回收子进程后退出
```

- PTY 输出**不得先按 UTF-8 解码再分块**：跨块的 UTF-8 字符、ANSI/OSC 序列会被破坏。
  宿主只做 base64 编码，解码与终端状态机由 xterm.js 处理。
- 单次事件载荷 ≤ 256 KB；当前读块 8 KB，base64 后约 11 KB。
- 前端 `xterm.onData` 按 48 KB UTF-8 分块，并在每个标签内串行调用 `Term.write`：
  既避免大粘贴超过 256 KB，也避免 nimi 工作池并发处理导致按键乱序。
- 输入在 `term:started` 之前进入 `pendingInput`，会话就绪后按原顺序冲刷。
- 应用关闭 / 窗口关闭时 `Term.stopAll()` 终止所有 shell 进程树。

## 3. 配置

`settings.json`：

```json
{
  "terminal": {
    "shell": "/bin/zsh",     // 留空自动检测 COMSPEC / SHELL
    "args": ["-i"]           // 可选启动参数
  }
}
```

- Windows 默认 `COMSPEC`（通常是 `cmd.exe`）；macOS 默认 `SHELL`，再回退 `/bin/zsh`；Linux 回退 `/bin/sh`。
- 设置弹窗「外部编辑器与终端」可修改。

## 4. UI

| 动作 | 行为 |
|---|---|
| `⌃J` / `Ctrl+J` | 展开 / 收起底部终端；展开时若无标签则新建并启动 |
| `+` / 「新建终端」 | 新增一个独立终端标签（独立 PTY + xterm 实例） |
| 标签上的 `×` | 关闭该终端标签并终止其 shell；关闭最后一个后显示空状态 |
| 点击标签 | 切换活动终端；若该标签尚未启动则自动启动 |
| 键盘输入 | 直接写入当前 PTY；提示符、行编辑、Ctrl-C、TUI 由 shell/程序自己处理 |
| 清屏按钮 | 只清当前 xterm 缓冲区，不结束 shell |
| 切换仓库 | 停止并关闭所有终端标签；终端保持展开时在新仓库新建一个 |

- xterm.js 实例常驻，普通 UI 重绘不会销毁终端。
- 终端面板尺寸变化时 `FitAddon` 重新计算 cols/rows 并同步到 PTY。

## 5. 安全

- 终端命令由用户自己输入；shell 以当前用户权限运行。
- 不读取、不注入仓库路径以外的凭据；子进程环境剔除 `GIT_DIR` / `GIT_WORK_TREE` /
  `GIT_INDEX_FILE` / `GIT_PREFIX`，并注入 `KNIT_REPO`、`KNIT_ROOT`。
- xterm.js 只渲染宿主送来的字节流，不执行其中的内容。
