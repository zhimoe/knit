## Interactive terminal sessions (docs/05).
##
## A session runs inside one background worker, reads the shell's stdout one
## byte at a time (a large `readData` blocks until the pipe fills or closes),
## and pushes `term:output` events via Nimi's lock-free `queuePageEvent`.
## `Term.write` / `Term.stop` reach the same process through a small locked
## registry. This is a pipe-mode command runner without PTY (docs/05 §2).

import std/[json, locks, os, osproc, streams, strutils, tables, times]

import nimi

import ./[env, events, gitops, store, types]
import ./services/common

type
  LiveSession = object
    process: Process
    stopped: bool

var
  sessionLock: Lock
  liveSessions: Table[string, LiveSession]

initLock(sessionLock)

proc stopAll*(): int =
  ## Window close: every terminal process must go with it.
  var ids: seq[string]
  acquire(sessionLock)
  for id in liveSessions.keys:
    ids.add id
  for id in ids:
    var entry = liveSessions[id]
    entry.stopped = true
    liveSessions[id] = entry
  release(sessionLock)
  for id in ids:
    acquire(sessionLock)
    let process = if liveSessions.hasKey(id): liveSessions[id].process else: nil
    release(sessionLock)
    if process != nil:
      try:
        process.inputStream.close()
      except CatchableError:
        discard
      killProcessTree(process, graceMs = 1500)
    result += 1

proc stopSession*(sessionId: string): bool =
  acquire(sessionLock)
  var entry: LiveSession
  var found = false
  if liveSessions.hasKey(sessionId):
    entry = liveSessions[sessionId]
    entry.stopped = true
    liveSessions[sessionId] = entry
    found = true
  release(sessionLock)
  if not found:
    return false
  try:
    entry.process.inputStream.close()
  except CatchableError:
    discard
  killProcessTree(entry.process, graceMs = 1500)
  result = true

proc writeSession*(sessionId, chunk: string): bool =
  acquire(sessionLock)
  var entry: LiveSession
  var found = false
  if liveSessions.hasKey(sessionId):
    entry = liveSessions[sessionId]
    found = not entry.stopped
  release(sessionLock)
  if not found:
    return false
  try:
    let input = entry.process.inputStream
    input.write(chunk)
    if not chunk.endsWith("\n"):
      input.write("\n")
    input.flush()
    result = true
  except CatchableError:
    result = false

proc resolveTerminalCommand*(settings: Settings): tuple[command: string, args: seq[string]] =
  ## Resolve the interactive shell from user settings, falling back to
  ## `COMSPEC` / `cmd.exe` on Windows or `SHELL` / `/bin/sh` on POSIX.
  let configured = settings.terminalShell.strip()
  if configured.len > 0:
    return (configured, settings.terminalArgs)
  let fallback = when defined(windows): getEnv("COMSPEC", "cmd.exe")
                 else: getEnv("SHELL", "/bin/sh")
  (fallback, settings.terminalArgs)

proc splitCompleteUtf8*(raw: string): tuple[ready, rest: string] =
  ## Split raw pipe bytes at a safe UTF-8 boundary. Incomplete trailing
  ## sequences (and a trailing CR, so CRLF stays paired) are held for the next
  ## read, preventing multi-byte characters from being mangled when a chunk
  ## boundary falls inside one.
  if raw.len == 0:
    return ("", "")
  var scanEnd = raw.len
  if raw[^1] == '\r':
    scanEnd = raw.len - 1
  var i = scanEnd
  var continuation = 0
  while i > 0 and (ord(raw[i - 1]) and 0xC0) == 0x80 and continuation < 3:
    dec i
    inc continuation
  if i == 0:
    # Only continuation bytes: keep at most one partial sequence.
    let splitAt = max(0, scanEnd - 3)
    return (raw[0 ..< splitAt], raw[splitAt .. ^1])
  let lead = ord(raw[i - 1])
  let needed =
    if lead < 0x80: 1
    elif (lead and 0xE0) == 0xC0: 2
    elif (lead and 0xF0) == 0xE0: 3
    elif (lead and 0xF8) == 0xF0: 4
    else: 0
  if needed == 0:
    # Invalid lead byte; let decodeProcessOutput sanitize the prefix.
    return (raw[0 ..< scanEnd], raw[scanEnd .. ^1])
  if scanEnd - (i - 1) < needed:
    return (raw[0 ..< i - 1], raw[i - 1 .. ^1])
  (raw[0 ..< scanEnd], raw[scanEnd .. ^1])

proc runTerminal*(repoPath, sessionId: string): JsonNode =
  ## Spawn the configured shell and stream its output until it exits.
  let resolved = resolveTerminalCommand(loadSettings())
  var process: Process
  try:
    const procOpts = when defined(windows): {poUsePath, poStdErrToStdOut, poDaemon}
                     else: {poUsePath, poStdErrToStdOut}
    process = startProcess(resolved.command, args = resolved.args,
                           workingDir = repoPath,
                           env = buildSanitizedGitEnv([
                             ("KNIT_REPO", repoPath),
                             ("KNIT_ROOT", loadSettings().root)]),
                           options = procOpts)
  except OSError as e:
    let errMsg = decodeProcessOutput(e.msg)
    emitEvent("term:exit", %*{"sessionId": sessionId, "code": -1,
      "error": errMsg})
    return %*{"code": -1, "error": errMsg}

  acquire(sessionLock)
  liveSessions[sessionId] = LiveSession(process: process)
  release(sessionLock)

  emitEvent("term:started", %*{"sessionId": sessionId,
    "command": resolved.command, "args": resolved.args})

  var collected = ""
  var pending = ""
  var lastFlush = epochTime()
  proc flush() =
    if pending.len > 0:
      emitEvent("term:output", %*{"sessionId": sessionId, "chunk": pending,
                                  "stream": "out"})
      pending = ""
      lastFlush = epochTime()

  try:
    let output = process.outputStream
    # Read 1 byte at a time on purpose: Nim's FileStream.readData maps to
    # fread(), which blocks until the requested byte count is filled or the
    # pipe closes. A 4 KB read therefore swallows all output until the process
    # exits (no streaming). Byte reads return as soon as data is available,
    # while libc's FILE buffer keeps the syscall count low. We do our own
    # batching/UTF-8 framing on top.
    var rawPending = ""
    var byteBuf: char
    while true:
      let n = output.readData(addr byteBuf, 1)
      if n <= 0:
        break
      rawPending.add byteBuf
      if byteBuf == '\n' or rawPending.len >= 4096 or
          epochTime() - lastFlush >= 0.08:
        let split = splitCompleteUtf8(rawPending)
        rawPending = split.rest
        if split.ready.len > 0:
          let clean = decodeProcessOutput(split.ready.replace("\r\n", "\n"))
          collected.add clean
          if collected.len > 64_000:
            collected = truncateUtf8(collected, 64_000)
          pending.add clean
          if epochTime() - lastFlush >= 0.08 or pending.len > 4096 or '\n' in pending:
            flush()
    if rawPending.len > 0:
      let clean = decodeProcessOutput(rawPending.replace("\r\n", "\n"))
      collected.add clean
      if collected.len > 64_000:
        collected = truncateUtf8(collected, 64_000)
      pending.add clean
  except CatchableError:
    discard
  flush()

  var code = -1
  try:
    code = process.waitForExit()
  except CatchableError:
    discard

  acquire(sessionLock)
  liveSessions.del(sessionId)
  release(sessionLock)

  try:
    process.close()
  except CatchableError:
    discard

  emitEvent("term:exit", %*{"sessionId": sessionId, "code": code,
                            "output": collected})
  result = %*{"code": code, "output": collected}

# --- terminal session management (Term.*) --------------------------------

proc startWork*(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let obj = payload(args)
      let repoPath = optStr(obj, "path")
      let sessionId = optStr(obj, "sessionId")
      if repoPath.len == 0 or sessionId.len == 0:
        return errEnvelope("internal", "缺少 path / sessionId")
      if not sessionId.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '-', '_'}):
        return errEnvelope("internal", "非法 sessionId")
      if not dirExists(repoPath):
        return errEnvelope("notFound", "仓库不存在")
      discard context.isCancelled
      let sessionResult = runTerminal(repoPath, sessionId)
      result = okEnvelope(%*{"sessionId": sessionId,
        "code": sessionResult{"code"}.getInt(-1)})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc writeWork*(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let obj = payload(args)
      let sessionId = optStr(obj, "sessionId")
      let chunk = optStr(obj, "chunk")
      if sessionId.len == 0:
        return errEnvelope("internal", "缺少 sessionId")
      discard context.isCancelled
      if writeSession(sessionId, chunk):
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
