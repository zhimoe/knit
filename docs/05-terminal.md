# 05 · 内置终端

> 底部抽屉提供一个基础的内置终端：在选中仓库的工作区启动用户配置的 shell，
> 管道模式流式收发命令与输出。**不接入任何 AI agent / Pi / Codex 功能。**

## 1. 行为

- 终端会话绑定 `(repo)`；切换仓库时终止旧会话（关闭 shell 进程）。
- 启动目录 = 仓库根目录。
- 环境：继承用户环境，清掉 `GIT_DIR` / `GIT_WORK_TREE` / `GIT_INDEX_FILE` /
  `GIT_PREFIX`，注入 `KNIT_REPO`、`KNIT_ROOT`，并设置
  `GIT_OPTIONAL_LOCKS=0` / `GIT_TERMINAL_PROMPT=1`。
- 命令是逐行写入 shell stdin 的；输出按字节流式读回并合批推送到页面。
- 无 PTY：不支持全屏 TUI、方向键编辑、Ctrl-C 等交互；UI 不把它当作完整终端模拟器。
  需要完整 TUI 时使用系统终端（P1 可接 ConPTY）。

## 2. 配置

`settings.json`：

```json
{
  "terminal": {
    "shell": "/bin/zsh",     // 留空自动检测 COMSPEC / SHELL
    "args": ["-l"]           // 可选启动参数
  }
}
```

- Windows 默认 `COMSPEC`（通常是 `cmd.exe`）。
- macOS / Linux 默认 `SHELL`，再回退 `/bin/sh`。
- 设置弹窗「外部编辑器与终端」可修改。

## 3. 进程与流式

```
Term.start → resolveTerminalCommand(settings) → spawn(shell, args, cwd=repo, env)
  stdout(逐字节读) → 按换行/80 ms 合批 → 事件 term:output {sessionId, chunk}
  exit             → 事件 term:exit {sessionId, code}
Term.write → 写 stdin 一行
Term.stop  → 关 stdin，1.5 s 后 kill 进程树
```

- `Term.start` 在后台池中运行到进程退出（timeout 0），页面不 await 它。
- 输出读取必须是**小缓冲/逐字节 `readData`**：管道上的大 buffer `fread`
  会阻塞到读满或 EOF，导致输出直到进程退出才出现（见 docs/07 §2.2）。
- 输出按 UTF-8 安全边界分帧，跨块的多字节字符不会被截断。
- 单会话输出保留最近 64 KB 用于退出事件；页面保留最近 400 条消息。

## 4. UI

| 动作 | 行为 |
|---|---|
| `⌃J` / `Ctrl+J` | 展开 / 收起底部终端 |
| 点击「终端」标签 | 展开并启动 shell（若尚未启动） |
| 输入命令 + `↵` | 写入 shell stdin；首次输入会自动启动会话 |
| 清屏按钮 | 停止当前 shell 并清空消息 |
| 切换仓库 | 停止当前 shell，按新仓库重新启动 |

## 5. 安全

- 终端命令由用户自己输入，Knit 不做命令过滤；shell 以当前用户权限运行。
- 不读取、不注入仓库路径以外的凭据；不把 `settings.json` 内容暴露给子进程。
- 关闭窗口 / 退出应用时 `Term.stopAll()` 终止所有 shell 进程树。
