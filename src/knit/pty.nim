## Pseudo-terminal process bridge.
##
## POSIX uses `posix_openpt` + `fork`/`execve`; Windows uses ConPTY
## (`CreatePseudoConsole`, Windows 10 1809+). The rest of Knit talks to a PTY
## as a byte stream: read available bytes, write raw input, resize.

import std/os

when defined(windows):
  import std/[algorithm, strutils, winlean, widestrs]
else:
  import std/posix

const
  PtyTimeout* = -2
  PtyEof* = -1

type
  PtyProcessObj* = object
    when defined(windows):
      hpc*: Handle
      processHandle*: Handle
      inputWrite*: Handle
      outputRead*: Handle
      closed*: bool
      exitGrace*: int        ## polls after child exit before reporting EOF
    else:
      masterFd*: cint
      pid*: Pid
      closed*: bool

  PtyProcess* = ptr PtyProcessObj

proc newPtyProcess(): PtyProcess =
  cast[PtyProcess](allocShared0(sizeof(PtyProcessObj)))

when defined(windows):
  type
    HPCON* = Handle
    COORD* = object
      X*: int16
      Y*: int16
    SIZE_T* = uint
    STARTUPINFOEXW* = object
      StartupInfo*: STARTUPINFO
      lpAttributeList*: pointer

  const
    EXTENDED_STARTUPINFO_PRESENT = 0x00080000'i32
    CREATE_UNICODE_ENVIRONMENT = 0x00000400'i32
    PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE = 0x00020016'u
    STARTF_USESTDHANDLES = 0x00000100'i32
    INFINITE = 0xFFFFFFFF'i32

  proc createPseudoConsole(size: COORD, hInput, hOutput: Handle,
                           dwFlags: DWORD, phPC: ptr HPCON): int32
    {.stdcall, dynlib: "kernel32", importc: "CreatePseudoConsole".}
  proc resizePseudoConsole(hPC: HPCON, size: COORD): int32
    {.stdcall, dynlib: "kernel32", importc: "ResizePseudoConsole".}
  proc closePseudoConsole(hPC: HPCON)
    {.stdcall, dynlib: "kernel32", importc: "ClosePseudoConsole".}
  proc initializeProcThreadAttributeList(lpAttributeList: pointer,
                                         dwAttributeCount: DWORD,
                                         dwFlags: DWORD,
                                         lpSize: ptr SIZE_T): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "InitializeProcThreadAttributeList".}
  proc updateProcThreadAttribute(lpAttributeList: pointer, dwFlags: DWORD,
                                 attribute: uint, lpValue: pointer,
                                 cbSize: SIZE_T, lpPreviousValue: pointer,
                                 lpReturnSize: ptr SIZE_T): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "UpdateProcThreadAttribute".}
  proc deleteProcThreadAttributeList(lpAttributeList: pointer)
    {.stdcall, dynlib: "kernel32", importc: "DeleteProcThreadAttributeList".}
  proc createProcessEx(lpApplicationName, lpCommandLine: WideCString,
                       lpProcessAttributes, lpThreadAttributes: pointer,
                       bInheritHandles: WINBOOL, dwCreationFlags: DWORD,
                       lpEnvironment, lpCurrentDirectory: WideCString,
                       lpStartupInfo: pointer,
                       lpProcessInformation: ptr PROCESS_INFORMATION): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "CreateProcessW".}

else:
  when defined(macosx):
    const
      TIOCSWINSZ = 0x80087467'u
      TIOCSCTTY = 0x20007461'u
  else:
    const
      TIOCSWINSZ = 0x5414'u
      TIOCSCTTY = 0x540E'u

  type
    Winsize* {.importc: "struct winsize", header: "<sys/ioctl.h>", bycopy.} = object
      ws_row*: cushort
      ws_col*: cushort
      ws_xpixel*: cushort
      ws_ypixel*: cushort

  proc posix_openpt(flags: cint): cint {.importc, header: "<stdlib.h>".}
  proc grantpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
  proc unlockpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
  proc ptsname(fd: cint): cstring {.importc, header: "<stdlib.h>".}

proc setWinsize(fd: cint, cols, rows: int) =
  when not defined(windows):
    var ws = Winsize(ws_col: cushort(max(2, cols)), ws_row: cushort(max(1, rows)))
    discard ioctl(fd, TIOCSWINSZ, addr ws)

when defined(windows):
  proc quoteWindowsArg(arg: string): string =
    if arg.len == 0:
      return "\"\""
    var needQuote = false
    for ch in arg:
      if ch in {' ', '\t', '\n', '\v', '"'}:
        needQuote = true
        break
    if not needQuote:
      return arg
    result = "\""
    var backslashes = 0
    for ch in arg:
      if ch == '\\':
        inc backslashes
      elif ch == '"':
        result.add repeat('\\', backslashes * 2 + 1)
        result.add '"'
        backslashes = 0
      else:
        result.add repeat('\\', backslashes)
        backslashes = 0
        result.add ch
    result.add repeat('\\', backslashes * 2)
    result.add '"'

  proc buildEnvBlock(env: openArray[(string, string)]): WideCString =
    # Windows expects the environment block sorted by name (case-insensitive);
    # an unsorted block can make child process initialization fail with
    # STATUS_DLL_INIT_FAILED (0xC0000142).
    var pairs: seq[(string, string)]
    for pair in env:
      if pair[0].len > 0:
        pairs.add pair
    pairs.sort(proc(a, b: (string, string)): int = cmpIgnoreCase(a[0], b[0]))

    var chars: seq[Utf16Char]
    for (key, value) in pairs:
      let w = newWideCString(key & "=" & value)
      for i in 0 ..< w.len:
        chars.add w[i]
      chars.add Utf16Char(0)
    chars.add Utf16Char(0)
    result = cast[WideCString](alloc0(max(2, chars.len) * sizeof(Utf16Char)))
    for i, ch in chars:
      result[i] = ch

  proc startPtyWindows(command: string, args: openArray[string], cwd: string,
                       env: openArray[(string, string)],
                       cols, rows: int): PtyProcess =
    var sa = SECURITY_ATTRIBUTES(
      nLength: int32(sizeof(SECURITY_ATTRIBUTES)),
      bInheritHandle: 1)
    var inputRead, inputWrite, outputRead, outputWrite: Handle
    if createPipe(inputRead, inputWrite, sa, 0) == 0:
      raiseOSError(OSErrorCode(getLastError().int))
    if createPipe(outputRead, outputWrite, sa, 0) == 0:
      discard closeHandle(inputRead)
      discard closeHandle(inputWrite)
      raiseOSError(OSErrorCode(getLastError().int))

    var hpc: HPCON
    let size = COORD(X: int16(max(2, cols)), Y: int16(max(1, rows)))
    if createPseudoConsole(size, inputRead, outputWrite, 0, addr hpc) != 0:
      discard closeHandle(inputRead)
      discard closeHandle(inputWrite)
      discard closeHandle(outputRead)
      discard closeHandle(outputWrite)
      raiseOSError(OSErrorCode(getLastError().int))
    # Keep the PTY-side pipe ends open until CreateProcessW has attached the
    # child. Closing them before the child connects leaves the pseudoconsole
    # with an invalid handle and the child dies with 0xC0000142
    # (STATUS_DLL_INIT_FAILED).

    var attrList: pointer
    var attrSize: SIZE_T
    discard initializeProcThreadAttributeList(nil, 1, 0, addr attrSize)
    attrList = alloc0(max(1, attrSize.int))
    let initOk = initializeProcThreadAttributeList(attrList, 1, 0, addr attrSize) != 0
    # PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE expects `lpValue` to *be* the HPCON
    # value, not a pointer to it (see the EchoCon sample and hcsshim). Passing
    # `addr hpc` makes Windows treat that stack address as a pseudoconsole
    # handle; the child then dies with 0xC0000142 (STATUS_DLL_INIT_FAILED).
    if not initOk or
        updateProcThreadAttribute(attrList, 0,
          PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, cast[pointer](hpc),
          SIZE_T(sizeof(HPCON)), nil, nil) == 0:
      if initOk:
        deleteProcThreadAttributeList(attrList)
      dealloc(attrList)
      closePseudoConsole(hpc)
      discard closeHandle(inputRead)
      discard closeHandle(outputWrite)
      discard closeHandle(inputWrite)
      discard closeHandle(outputRead)
      raiseOSError(OSErrorCode(getLastError().int))

    var si = STARTUPINFOEXW()
    si.StartupInfo.cb = int32(sizeof(STARTUPINFOEXW))
    # When the host's stdout/stderr are redirected (CI runners, GUI apps), a
    # child created without STARTF_USESTDHANDLES inherits those redirected
    # handles by value and writes there instead of to the pseudoconsole.
    # Requesting STARTF_USESTDHANDLES with NULL handles keeps the child on the
    # ConPTY; bInheritHandles stays FALSE, so nothing is inherited.
    si.StartupInfo.dwFlags = STARTF_USESTDHANDLES
    si.lpAttributeList = attrList

    var cmdLine = quoteWindowsArg(command)
    for arg in args:
      cmdLine.add " "
      cmdLine.add quoteWindowsArg(arg)
    let appName = newWideCString(command)
    let cmdW = newWideCString(cmdLine)
    let cwdW = newWideCString(cwd)
    let envW = buildEnvBlock(env)

    var pi: PROCESS_INFORMATION
    let ok = createProcessEx(appName, cmdW, nil, nil, 0,
      EXTENDED_STARTUPINFO_PRESENT or CREATE_UNICODE_ENVIRONMENT,
      envW, cwdW, addr si, addr pi)
    dealloc(cast[pointer](envW))
    deleteProcThreadAttributeList(attrList)
    dealloc(attrList)
    if ok == 0:
      closePseudoConsole(hpc)
      discard closeHandle(inputRead)
      discard closeHandle(outputWrite)
      discard closeHandle(inputWrite)
      discard closeHandle(outputRead)
      raiseOSError(OSErrorCode(getLastError().int))
    discard closeHandle(pi.hThread)
    # Now that the child is attached, release the PTY-side ends so the
    # pseudoconsole can detect a broken channel when the session closes.
    discard closeHandle(inputRead)
    discard closeHandle(outputWrite)

    result = newPtyProcess()
    result.hpc = hpc
    result.processHandle = pi.hProcess
    result.inputWrite = inputWrite
    result.outputRead = outputRead

proc startPty*(command: string, args: openArray[string], cwd: string,
               env: openArray[(string, string)], cols, rows: int): PtyProcess =
  when defined(windows):
    let resolved = block:
      let found = findExe(command)
      if found.len > 0: found elif fileExists(command): command else: command
    startPtyWindows(resolved, args, cwd, env, cols, rows)
  else:
    let resolved = block:
      let found = findExe(command)
      if found.len > 0: found elif fileExists(command): command else: command
    let master = posix_openpt(O_RDWR or O_NOCTTY)
    if master < 0:
      raiseOSError(osLastError())
    if grantpt(master) != 0 or unlockpt(master) != 0:
      discard close(master)
      raiseOSError(osLastError())
    let slaveName = $ptsname(master)
    setWinsize(master, cols, rows)

    var argList = @[resolved]
    for arg in args:
      argList.add arg
    let argv = allocCStringArray(argList)
    var envList: seq[string]
    for (key, value) in env:
      envList.add key & "=" & value
    let envp = allocCStringArray(envList)
    let exeC = resolved.cstring
    let slaveC = slaveName.cstring
    let cwdC = cwd.cstring

    let pid = fork()
    if pid < 0:
      let err = osLastError()
      deallocCStringArray(argv)
      deallocCStringArray(envp)
      discard close(master)
      raiseOSError(err)
    if pid == 0:
      # Child: only async-signal-safe calls until execve.
      discard setsid()
      let slave = posix.open(slaveC, O_RDWR)
      if slave < 0:
        posix.exitnow(127)
      discard ioctl(slave, TIOCSCTTY, 0)
      discard dup2(slave, 0)
      discard dup2(slave, 1)
      discard dup2(slave, 2)
      if slave > 2:
        discard close(slave)
      discard close(master)
      discard chdir(cwdC)
      discard execve(exeC, argv, envp)
      posix.exitnow(127)

    deallocCStringArray(argv)
    deallocCStringArray(envp)
    result = newPtyProcess()
    result.masterFd = master
    result.pid = pid

proc readPty*(p: PtyProcess, buf: pointer, len: int, timeoutMs = 100): int =
  ## Returns bytes read, `PtyTimeout` if nothing is available yet, or `PtyEof`.
  if p == nil or p.closed:
    return PtyEof
  when defined(windows):
    var avail: int32
    if peekNamedPipe(p.outputRead, nil, 0, nil, addr avail, nil) == false:
      return PtyEof
    if avail <= 0:
      # ConPTY keeps the output pipe open until ClosePseudoConsole, so a
      # broken-pipe EOF never arrives. Watch the child instead; after it exits
      # allow a short grace for the final bytes, then report EOF so
      # streamTerminal can call waitPty/closePty and release the reader.
      if waitForSingleObject(p.processHandle, 0) == 0:
        if p.exitGrace < 5:
          inc p.exitGrace
          sleep(10)
          return PtyTimeout
        return PtyEof
      p.exitGrace = 0
      sleep(10)
      return PtyTimeout
    p.exitGrace = 0
    let want = min(len.int32, avail)
    var got: int32
    if readFile(p.outputRead, buf, want, addr got, nil) == 0 or got <= 0:
      return PtyEof
    got.int
  else:
    if p.masterFd < 0:
      return PtyEof
    var fds: TFdSet
    FD_ZERO(fds)
    FD_SET(p.masterFd, fds)
    var tv = Timeval(tv_sec: Time(timeoutMs div 1000),
                     tv_usec: Suseconds((timeoutMs mod 1000) * 1000))
    let ready = select(p.masterFd + 1, addr fds, nil, nil, addr tv)
    if ready < 0:
      if errno == EINTR:
        return PtyTimeout
      return PtyEof
    if ready == 0:
      return PtyTimeout
    let n = posix.read(p.masterFd, buf, len)
    if n < 0:
      if errno in [EAGAIN, EWOULDBLOCK, EINTR]:
        return PtyTimeout
      return PtyEof
    if n == 0:
      return PtyEof
    n

proc writePty*(p: PtyProcess, data: string): bool =
  if p == nil or p.closed or data.len == 0:
    return false
  when defined(windows):
    var written: int32
    writeFile(p.inputWrite, unsafeAddr data[0], int32(data.len),
              addr written, nil) != 0 and written > 0
  else:
    var offset = 0
    while offset < data.len:
      let n = posix.write(p.masterFd, unsafeAddr data[offset], data.len - offset)
      if n < 0:
        if errno == EINTR:
          continue
        return false
      if n == 0:
        return false
      offset += n
    true

proc resizePty*(p: PtyProcess, cols, rows: int) =
  when defined(windows):
    if p != nil and not p.closed:
      discard resizePseudoConsole(p.hpc,
        COORD(X: int16(max(2, cols)), Y: int16(max(1, rows))))
  else:
    if p != nil and not p.closed:
      setWinsize(p.masterFd, cols, rows)

proc waitPty*(p: PtyProcess): int =
  when defined(windows):
    if p == nil:
      return -1
    discard waitForSingleObject(p.processHandle, INFINITE)
    var code: int32
    if getExitCodeProcess(p.processHandle, code) == 0:
      return -1
    code.int
  else:
    if p == nil:
      return -1
    var status: cint
    if waitpid(p.pid, status, 0) < 0:
      return -1
    if WIFEXITED(status):
      WEXITSTATUS(status).int
    elif WIFSIGNALED(status):
      128 + WTERMSIG(status).int
    else:
      -1

proc stopPty*(p: PtyProcess) =
  ## Terminate the shell/process group. `waitPty` still reaps the child and the
  ## reader thread remains the only owner of `masterFd` / `outputRead`; closing
  ## those here would race with `readPty` on another thread. The `closed` flag
  ## makes the reader leave its loop promptly.
  if p == nil or p.closed:
    return
  when defined(windows):
    discard terminateProcess(p.processHandle, 1)
    closePseudoConsole(p.hpc)
    p.hpc = 0
    if p.inputWrite != 0:
      discard closeHandle(p.inputWrite)
      p.inputWrite = 0
    p.closed = true
  else:
    # Closing a terminal tab means killing its process tree. SIGKILL avoids a
    # stuck reader thread when the foreground app ignores SIGTERM.
    discard kill(Pid(-p.pid), SIGKILL)
    discard kill(p.pid, SIGKILL)
    p.closed = true

proc closePty*(p: PtyProcess) =
  if p == nil:
    return
  when defined(windows):
    if p.hpc != 0:
      closePseudoConsole(p.hpc)
      p.hpc = 0
    if p.inputWrite != 0:
      discard closeHandle(p.inputWrite)
      p.inputWrite = 0
    if p.outputRead != 0:
      discard closeHandle(p.outputRead)
      p.outputRead = 0
    if p.processHandle != 0:
      discard closeHandle(p.processHandle)
      p.processHandle = 0
    p.closed = true
  else:
    if p.masterFd >= 0:
      discard close(p.masterFd)
      p.masterFd = -1
    p.closed = true
  deallocShared(cast[pointer](p))
