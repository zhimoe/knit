## Interactive terminal sessions backed by a real PTY (docs/05).
##
## POSIX uses `posix_openpt` + `fork` (see `pty.nim`); Windows uses ConPTY.
## Each session owns a dedicated detached reader thread that pushes raw output
## bytes as base64 `term:data` events; xterm.js renders them in the page.
## `Term.write` sends raw keyboard bytes and `Term.resize` updates the window.

import std/[base64, json, locks, os, strtabs, strutils, tables]

when defined(windows):
  import std/winlean
else:
  import std/posix

import nimi

import ./[env, events, pty, store, types]
import ./services/common

const TerminalSessionIdMax = 128

type
  LiveSession = object
    terminal: PtyProcess
    stopped: bool

  TerminalJob = object
    ## Fixed-size id: the job is stored inside the leaked `Thread` slot and
    ## must not retain a GC-managed string past the caller's lifetime.
    sessionId: array[TerminalSessionIdMax, char]
    terminal: PtyProcess

var
  sessionLock: Lock
  liveSessions: Table[string, LiveSession]

initLock(sessionLock)

proc jobSessionId(job: TerminalJob): string =
  var n = 0
  while n < TerminalSessionIdMax and job.sessionId[n] != '\0':
    inc n
  result = newString(n)
  if n > 0:
    copyMem(addr result[0], unsafeAddr job.sessionId[0], n)

proc newThreadSlot(): ptr Thread[TerminalJob] =
  ## Detached threads outlive the stack frame that called `createThread`, but
  ## Nim's runtime keeps reading `Thread` (proc pointer + argument) until the
  ## OS thread returns. Allocate it on the shared heap and intentionally keep
  ## it for the process lifetime (~one small slot per terminal tab); the OS
  ## reclaims the thread stack on detach, so the leak is bounded and tiny.
  cast[ptr Thread[TerminalJob]](
    allocShared0(sizeof(Thread[TerminalJob])))

proc detachThread(thread: var Thread[TerminalJob]) =
  ## Each terminal owns a long-lived reader thread. Detach it so the OS
  ## reclaims resources on exit without keeping joinable handles around.
  when defined(windows):
    if thread.sys != 0:
      discard closeHandle(thread.sys)
  else:
    if cast[uint](thread.sys) != 0:
      # `Thread.sys` is `Pthread` on macOS but a distinct `SysThread` on
      # Linux; a bit cast keeps the same pthread_t value on both.
      discard pthread_detach(cast[Pthread](thread.sys))

proc stopAll*(): int =
  ## Window close: every terminal process must go with it.
  ##
  ## `stopPty` waits for the per-session lock: the reader thread only frees the
  ## PTY after deleting its table entry under that same lock, so no call here
  ## can touch a freed `PtyProcess`.
  acquire(sessionLock)
  for id, entry in liveSessions.mpairs:
    entry.stopped = true
    if entry.terminal != nil:
      stopPty(entry.terminal)
    inc result
  release(sessionLock)

proc stopSession*(sessionId: string): bool =
  acquire(sessionLock)
  result = liveSessions.hasKey(sessionId)
  if result:
    liveSessions[sessionId].stopped = true
    stopPty(liveSessions[sessionId].terminal)
  release(sessionLock)

proc writeSession*(sessionId, data: string): bool =
  if data.len == 0:
    return true
  acquire(sessionLock)
  result = liveSessions.hasKey(sessionId) and
           not liveSessions[sessionId].stopped
  if result:
    result = writePty(liveSessions[sessionId].terminal, data)
  release(sessionLock)

proc resizeSession*(sessionId: string, cols, rows: int): bool =
  acquire(sessionLock)
  result = liveSessions.hasKey(sessionId) and
           not liveSessions[sessionId].stopped
  if result:
    resizePty(liveSessions[sessionId].terminal, cols, rows)
  release(sessionLock)

proc resolveTerminalCommand*(settings: Settings): tuple[command: string, args: seq[string]] =
  ## Resolve the interactive shell from user settings, falling back to
  ## `COMSPEC` / `cmd.exe` on Windows or `SHELL` / `/bin/sh` on POSIX.
  let configured = settings.terminalShell.strip()
  if configured.len > 0:
    return (configured, settings.terminalArgs)
  let fallback = when defined(windows):
                   getEnv("COMSPEC", "cmd.exe")
                 elif defined(macosx):
                   getEnv("SHELL", "/bin/zsh")
                 else:
                   getEnv("SHELL", "/bin/sh")
  (fallback, settings.terminalArgs)

proc spawnTerminal(repoPath, sessionId: string, cols, rows: int):
    tuple[terminal: PtyProcess, command: string, args: seq[string]] =
  ## Spawn the configured shell, register the live session and announce it.
  ## The caller owns the output loop.
  let resolved = resolveTerminalCommand(loadSettings())
  var envSeq: seq[(string, string)]
  let currentTerm = getEnv("TERM")
  let termType = if currentTerm.len == 0 or currentTerm == "dumb":
                   "xterm-256color"
                 else:
                   currentTerm
  let envTable = buildSanitizedGitEnv([
    ("KNIT_REPO", repoPath),
    ("KNIT_ROOT", loadSettings().root),
    ("TERM", termType),
    ("COLORTERM", getEnv("COLORTERM", "truecolor"))])
  for key in envTable.keys:
    envSeq.add (key, envTable[key])

  let terminal = startPty(resolved.command, resolved.args, repoPath, envSeq,
                          cols, rows)
  acquire(sessionLock)
  liveSessions[sessionId] = LiveSession(terminal: terminal)
  release(sessionLock)
  emitEvent("term:started", %*{"sessionId": sessionId,
    "command": resolved.command, "args": resolved.args,
    "cols": cols, "rows": rows})
  (terminal, resolved.command, resolved.args)

proc streamTerminal(sessionId: string, terminal: PtyProcess): int =
  try:
    var buf: array[8192, char]
    while true:
      let n = readPty(terminal, addr buf[0], buf.len, 100)
      if n > 0:
        var chunk = newString(n)
        copyMem(addr chunk[0], addr buf[0], n)
        emitEvent("term:data", %*{"sessionId": sessionId,
          "data": base64.encode(chunk)})
      elif n == PtyEof:
        break
  except CatchableError:
    discard

  result = waitPty(terminal)
  acquire(sessionLock)
  liveSessions.del(sessionId)
  release(sessionLock)
  closePty(terminal)
  emitEvent("term:exit", %*{"sessionId": sessionId, "code": result})

proc terminalThread(job: TerminalJob) {.thread.} =
  {.cast(gcsafe).}:
    discard streamTerminal(jobSessionId(job), job.terminal)

proc runTerminal*(repoPath, sessionId: string, cols = 80, rows = 24): JsonNode =
  ## Blocking form used by tests; the IPC path uses a dedicated thread.
  try:
    let spawned = spawnTerminal(repoPath, sessionId, cols, rows)
    let code = streamTerminal(sessionId, spawned.terminal)
    result = %*{"code": code}
  except OSError as e:
    let errMsg = decodeProcessOutput(e.msg)
    emitEvent("term:exit", %*{"sessionId": sessionId, "code": -1,
      "error": errMsg})
    result = %*{"code": -1, "error": errMsg}

# --- terminal session management (Term.*) --------------------------------

proc startWork*(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let obj = payload(args)
      let repoPath = optStr(obj, "path")
      let sessionId = optStr(obj, "sessionId")
      if repoPath.len == 0 or sessionId.len == 0:
        return errEnvelope("internal", "缺少 path / sessionId")
      if sessionId.len > TerminalSessionIdMax:
        return errEnvelope("internal", "sessionId 过长")
      if not sessionId.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '-', '_'}):
        return errEnvelope("internal", "非法 sessionId")
      if not dirExists(repoPath):
        return errEnvelope("notFound", "仓库不存在")
      discard context.isCancelled
      var spawned: tuple[terminal: PtyProcess, command: string, args: seq[string]]
      try:
        spawned = spawnTerminal(repoPath, sessionId,
          optInt(obj, "cols", 80), optInt(obj, "rows", 24))
      except OSError as e:
        let errMsg = decodeProcessOutput(e.msg)
        emitEvent("term:exit", %*{"sessionId": sessionId, "code": -1,
          "error": errMsg})
        return okEnvelope(%*{"sessionId": sessionId, "code": -1})

      var job = TerminalJob(terminal: spawned.terminal)
      for i, ch in sessionId:
        job.sessionId[i] = ch
      let slot = newThreadSlot()
      try:
        createThread(slot[], terminalThread, job)
      except CatchableError:
        acquire(sessionLock)
        liveSessions.del(sessionId)
        release(sessionLock)
        stopPty(spawned.terminal)
        closePty(spawned.terminal)
        deallocShared(cast[pointer](slot))
        raise
      detachThread(slot[])
      result = okEnvelope(%*{"sessionId": sessionId, "code": 0})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc writeWork*(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let obj = payload(args)
      let sessionId = optStr(obj, "sessionId")
      if sessionId.len == 0:
        return errEnvelope("internal", "缺少 sessionId")
      discard context.isCancelled
      let data = optStr(obj, "data")
      var decoded: string
      try:
        decoded = base64.decode(data)
      except CatchableError:
        return errEnvelope("internal", "非法终端输入编码")
      if writeSession(sessionId, decoded):
        result = okEnvelope(%*{"ok": true})
      else:
        result = errEnvelope("notFound", "终端会话未运行")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc resizeWork*(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let obj = payload(args)
      let sessionId = optStr(obj, "sessionId")
      if sessionId.len == 0:
        return errEnvelope("internal", "缺少 sessionId")
      discard context.isCancelled
      let cols = max(2, optInt(obj, "cols", 80))
      let rows = max(1, optInt(obj, "rows", 24))
      if resizeSession(sessionId, cols, rows):
        result = okEnvelope(%*{"ok": true})
      else:
        result = errEnvelope("notFound", "终端会话未运行")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc stopWork*(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let obj = payload(args)
      let sessionId = optStr(obj, "sessionId")
      discard context.isCancelled
      discard stopSession(sessionId)
      result = okEnvelope(%*{"ok": true})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)
