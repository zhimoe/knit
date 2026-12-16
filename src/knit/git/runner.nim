## Git CLI process runner, timeout/lock-retry plumbing, and bounded console ring.

import std/[json, locks, monotimes, os, osproc, streams, strutils, strtabs, times]
when defined(posix):
  import std/posix

import ../[env, events, types]

type
  GitResult* = object
    code*: int
    output*: string
    error*: string
    ms*: int64
    timedOut*: bool
    outputTruncated*: bool

  ConsoleEntry* = object
    cmd*: string
    ms*: int64
    ok*: bool
    detail*: string

const
  DrainLimit = 8 * 1024 * 1024   ## 8 MB per stream; larger git output is not
                                 ## useful to the UI and would blow the IPC cap.
  ConsoleLimit = 500

type
  SharedConsoleEntry = object
    cmdPtr: ptr UncheckedArray[char]
    cmdLen: int
    ms: int64
    ok: bool
    detailPtr: ptr UncheckedArray[char]
    detailLen: int

var
  consoleLock: Lock
  consoleRing: array[ConsoleLimit, SharedConsoleEntry]
  consoleHead = 0
  consoleCount = 0

initLock(consoleLock)

proc freeSharedConsole(e: var SharedConsoleEntry) =
  if e.cmdPtr != nil:
    deallocShared(e.cmdPtr)
    e.cmdPtr = nil
  e.cmdLen = 0
  if e.detailPtr != nil:
    deallocShared(e.detailPtr)
    e.detailPtr = nil
  e.detailLen = 0

proc allocSharedStr(s: string): (ptr UncheckedArray[char], int) =
  if s.len == 0:
    return (nil, 0)
  let buf = cast[ptr UncheckedArray[char]](allocShared(s.len))
  copyMem(buf, unsafeAddr s[0], s.len)
  (buf, s.len)

proc readSharedStr(p: ptr UncheckedArray[char], n: int): string =
  if p == nil or n <= 0:
    return ""
  result = newString(n)
  copyMem(addr result[0], p, n)

# --- process plumbing ------------------------------------------------------

proc gitBin*(): string =
  let explicit = getEnv(EnvKnitGit).strip()
  if explicit.len > 0:
    return explicit
  if findExe("git").len > 0:
    return "git"
  let detected = detectGitBinary()
  if detected.len > 0:
    return detected
  "git"

proc buildEnv(extra: seq[(string, string)]): StringTableRef =
  buildSanitizedGitEnv(extra)

proc recordCommand(args: openArray[string], ms: int64, ok: bool,
                   detail = "") =
  var display = "git"
  for arg in args:
    if arg.len == 0:
      continue
    display.add ' '
    if arg.contains(' ') or arg.contains('\t'):
      display.add '"' & arg & '"'
    else:
      display.add arg
  var shortDetail = detail.strip()
  if shortDetail.len > 500:
    shortDetail = shortDetail[0 ..< 500]
  let (cp, cl) = allocSharedStr(display)
  let (dp, dl) = allocSharedStr(shortDetail)
  acquire(consoleLock)
  if consoleCount == ConsoleLimit:
    freeSharedConsole(consoleRing[consoleHead])
    consoleHead = (consoleHead + 1) mod ConsoleLimit
    dec consoleCount
  let idx = (consoleHead + consoleCount) mod ConsoleLimit
  consoleRing[idx] = SharedConsoleEntry(
    cmdPtr: cp, cmdLen: cl, ms: ms, ok: ok, detailPtr: dp, detailLen: dl)
  inc consoleCount
  release(consoleLock)
  emitEvent("git:command", %*{"cmd": display, "ms": ms, "ok": ok,
                               "detail": shortDetail})

proc consoleEntries*(): seq[ConsoleEntry] =
  acquire(consoleLock)
  result = newSeqOfCap[ConsoleEntry](consoleCount)
  for i in 0 ..< consoleCount:
    let idx = (consoleHead + i) mod ConsoleLimit
    let e = consoleRing[idx]
    result.add ConsoleEntry(
      cmd: readSharedStr(e.cmdPtr, e.cmdLen),
      ms: e.ms,
      ok: e.ok,
      detail: readSharedStr(e.detailPtr, e.detailLen))
  release(consoleLock)

proc clearConsole*() =
  acquire(consoleLock)
  for i in 0 ..< consoleCount:
    let idx = (consoleHead + i) mod ConsoleLimit
    freeSharedConsole(consoleRing[idx])
  consoleHead = 0
  consoleCount = 0
  release(consoleLock)

type
  SharedBuf = object
    data: ptr UncheckedArray[char]
    len, cap: int

  DrainCtx = object
    stream: Stream
    buf: ptr SharedBuf
    limit: int
    truncated: bool

proc appendShared(buf: ptr SharedBuf, src: pointer, n: int) =
  ## Reader threads must not hand GC-managed strings to the worker. They append
  ## raw bytes into shared memory; the worker materialises the string after the
  ## join. This keeps every Nim string owned by one thread.
  if n <= 0:
    return
  let need = buf.len + n
  if need > buf.cap:
    var cap = max(4096, buf.cap * 2)
    while cap < need:
      cap *= 2
    let fresh = cast[ptr UncheckedArray[char]](allocShared(cap))
    if buf.len > 0 and buf.data != nil:
      copyMem(fresh, buf.data, buf.len)
    if buf.data != nil:
      deallocShared(buf.data)
    buf.data = fresh
    buf.cap = cap
  copyMem(addr buf.data[buf.len], src, n)
  buf.len = need

proc takeShared(buf: ptr SharedBuf): string =
  result = newString(buf.len)
  if buf.len > 0 and buf.data != nil:
    copyMem(addr result[0], buf.data, buf.len)
  if buf.data != nil:
    deallocShared(buf.data)
  buf.data = nil
  buf.len = 0
  buf.cap = 0

proc drainWorker(ctx: ptr DrainCtx) {.thread.} =
  var chunk: array[8192, char]
  while true:
    let n = ctx.stream.readData(addr chunk[0], chunk.len)
    if n <= 0:
      break
    if n > ctx.limit - ctx.buf.len:
      ctx.truncated = true
    if ctx.buf.len < ctx.limit:
      let take = min(n, ctx.limit - ctx.buf.len)
      appendShared(ctx.buf, addr chunk[0], take)
    # Once the cap is hit we keep draining but stop buffering: the child must
    # never block on a full pipe.

proc killProcessTree*(process: Process, graceMs = 200) =
  ## Terminate a child process and its descendants (docs/04 §2, docs/07 M3.1).
  if process == nil:
    return
  let pid = process.processID
  when defined(windows):
    try:
      let tk = startProcess("taskkill", args = @["/T", "/F", "/PID", $pid],
                            options = {poUsePath, poDaemon})
      discard waitForExit(tk, 3000)
      tk.close()
    except CatchableError:
      discard
    try:
      process.kill()
    except CatchableError:
      discard
  elif defined(posix):
    if pid > 0:
      # Signal both the process group (-pid) and the process itself.
      discard posix.kill(Pid(-pid), SIGTERM)
      discard posix.kill(Pid(pid), SIGTERM)
    try:
      process.terminate()
    except CatchableError:
      discard
    var waited = 0
    while waited < graceMs:
      if process.peekExitCode() >= 0:
        return
      sleep(25)
      waited += 25
    if pid > 0:
      discard posix.kill(Pid(-pid), SIGKILL)
      discard posix.kill(Pid(pid), SIGKILL)
    try:
      process.kill()
    except CatchableError:
      discard
  else:
    try:
      process.kill()
    except CatchableError:
      discard

proc runGitOnce(cwd: string, args: openArray[string], stdin = "",
                timeoutMs = 30_000,
                extraEnv: seq[(string, string)] = @[],
                okCodes: seq[int] = @[0]): GitResult =
  ## Spawn git, capture stdout/stderr on two drain threads, enforce a timeout.
  ## `cwd` is passed via `-C` so the caller's working directory never matters.
  var argv = @["-C", cwd, "-c", "core.quotePath=false"]
  argv.add @args
  let started = getMonoTime()
  var process: Process
  try:
    const procOpts = when defined(windows): {poUsePath, poDaemon} else: {poUsePath}
    process = startProcess(gitBin(), args = argv, env = buildEnv(extraEnv),
                           options = procOpts)
  except OSError as e:
    let ms = (getMonoTime() - started).inMilliseconds
    let errMsg = decodeProcessOutput(e.msg)
    result = GitResult(code: -1, error: errMsg, ms: ms)
    recordCommand(args, ms, false, errMsg)
    return

  var outBuf = SharedBuf()
  var errBuf = SharedBuf()
  var outCtx = DrainCtx(stream: process.outputStream, buf: addr outBuf,
                        limit: DrainLimit)
  var errCtx = DrainCtx(stream: process.errorStream, buf: addr errBuf,
                        limit: DrainLimit)
  var outThread: Thread[ptr DrainCtx]
  var errThread: Thread[ptr DrainCtx]
  createThread(outThread, drainWorker, addr outCtx)
  createThread(errThread, drainWorker, addr errCtx)

  try:
    if stdin.len > 0:
      let input = process.inputStream
      input.write(stdin)
      input.flush()
    let input = process.inputStream
    input.close()             # EOF: git commit -F - waits for this
  except CatchableError:
    discard

  var code: int
  var waitError = ""
  try:
    code = waitForExit(process, timeoutMs)
  except CatchableError as e:
    code = -1
    waitError = e.msg
  let elapsed = (getMonoTime() - started).inMilliseconds
  if elapsed >= timeoutMs.int64:
    result.timedOut = true
    killProcessTree(process, graceMs = 2000)
  joinThread(outThread)
  joinThread(errThread)
  try:
    process.close()
  except CatchableError:
    discard

  let outText = takeShared(addr outBuf)
  let errText = takeShared(addr errBuf)
  result.code = code
  result.outputTruncated = outCtx.truncated
  result.output = decodeProcessOutput(outText)
  result.error = decodeProcessOutput(errText & waitError)
  result.ms = elapsed
  let ok = code in okCodes
  recordCommand(args, elapsed, ok, if ok: "" else: result.error)

proc isLockContention(res: GitResult): bool =
  let low = res.error.toLowerAscii()
  "index.lock" in low or "unable to create" in low

proc runGit*(cwd: string, args: openArray[string], stdin = "",
             timeoutMs = 30_000,
             extraEnv: seq[(string, string)] = @[],
             okCodes: seq[int] = @[0],
             retryLock = false): GitResult =
  ## Run git with optional index.lock retry backoff (50/150/400 ms, docs/04 §6).
  result = runGitOnce(cwd, args, stdin, timeoutMs, extraEnv, okCodes)
  if retryLock and result.code notin okCodes and not result.timedOut and
      isLockContention(result):
    for delay in [50, 150, 400]:
      sleep(delay)
      result = runGitOnce(cwd, args, stdin, timeoutMs, extraEnv, okCodes)
      if result.code in okCodes or result.timedOut or not isLockContention(result):
        break

proc quotePath*(path: string): string =
  ## Only used for display; git argv is passed as an array on purpose.
  path.replace('\\', '/')

proc unquoteGitPath(path: string): string =
  ## Undo git's C-style path quoting when core.quotePath does not cover it
  ## (tabs/newlines in names). Invalid escapes are kept verbatim.
  if path.len < 2 or path[0] != '"':
    return path
  var i = 1
  while i < path.len:
    if path[i] == '"':
      break
    if path[i] == '\\' and i + 1 < path.len:
      inc i
      case path[i]
      of 'n': result.add '\n'
      of 't': result.add '\t'
      of 'r': result.add '\r'
      of '"': result.add '"'
      of '\\': result.add '\\'
      elif path[i] in {'0'..'7'}:
        var value = 0
        var count = 0
        while count < 3 and i < path.len and path[i] in {'0'..'7'}:
          value = value * 8 + (ord(path[i]) - ord('0'))
          inc i
          inc count
        dec i
        result.add char(value)
      else:
        result.add path[i]
    else:
      result.add path[i]
    inc i

proc stripDiffPrefix*(path: string): string =
  ## `a/x`, `b/x` → `x`; `/dev/null` stays.
  var p = path.unquoteGitPath()
  if p == "/dev/null":
    return p
  if p.len >= 2 and p[1] == '/':
    p = p[2 .. ^1]
  p

proc gitDirOf*(repoPath: string): string =
  ## Resolve the actual git dir: plain `.git` dir, or the `gitdir:` file used
  ## by worktrees and submodules.
  let dotGit = repoPath / ".git"
  if dirExists(dotGit):
    return dotGit
  if fileExists(dotGit):
    try:
      let text = readFile(dotGit).strip()
      if text.startsWith("gitdir:"):
        let target = text["gitdir:".len .. ^1].strip()
        let resolved = if target.isAbsolute: target else: repoPath / target
        if dirExists(resolved):
          return resolved
    except CatchableError:
      discard
  ""

proc gitVersion*(repoPath: string): GitResult =
  runGit(repoPath, ["--version"])
