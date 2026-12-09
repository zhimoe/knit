## Rolling redacted file logger (docs/03 §9, docs/07 M5.7, AGENTS.md §2).
##
## Built on top of `nimi/log` primitives while preserving Knit's `repoId` path
## hashing (`path#<repoId>`) and `<dataDir>/logs/knit.log` layout.

import std/[locks, os, strutils, times]

import nimi/log as nimilog

import ./[store, types]

export nimilog.LogLevel, nimilog.parseLogLevel, nimilog.safeEcho

const
  MaxLogBytes* = 2 * 1024 * 1024
  MaxLogFiles* = 5

var logLock: Lock
initLock(logLock)

proc replacePathToken(text, needle, replacement: string): string =
  if needle.len < 3:
    return text
  when defined(windows):
    let lowNeedle = needle.toLowerAscii()
    var i = 0
    result = newStringOfCap(text.len)
    while i < text.len:
      if i + needle.len <= text.len and
          text[i ..< i + needle.len].toLowerAscii() == lowNeedle:
        result.add replacement
        i += needle.len
      else:
        result.add text[i]
        inc i
  else:
    text.replace(needle, replacement)

proc redact*(message: string, sensitivePaths: openArray[string] = []): string =
  ## Replace known filesystem paths with stable `repoId` hashes and redact tokens.
  result = message.replace('\\', '/')
  for p in sensitivePaths:
    let norm = normalizePath(p)
    if norm.len >= 3:
      result = replacePathToken(result, norm, "path#" & repoId(norm))
  let home = normalizePath(getHomeDir())
  if home.len >= 3:
    result = replacePathToken(result, home, "~")
  result = nimilog.redactTokens(result)
  if result.len > 400:
    result = truncateUtf8(result, 400) & "…"

proc logPath*(): string =
  dataDir() / "logs" / "knit.log"

proc rotateIfNeeded(path: string, maxBytes: int) =
  if not fileExists(path):
    return
  try:
    if getFileSize(path) < maxBytes:
      return
    for i in countdown(MaxLogFiles - 1, 1):
      let src = if i == 1: path else: path & "." & $(i - 1)
      let dst = path & "." & $i
      if fileExists(src):
        if fileExists(dst):
          removeFile(dst)
        moveFile(src, dst)
  except CatchableError:
    discard

proc writeLog*(level: LogLevel, scope, message: string,
               sensitivePaths: openArray[string] = [],
               maxBytes = MaxLogBytes) =
  let settings = loadSettings()
  let configured = parseLogLevel(settings.logLevel)
  if level > configured:
    return
  var paths = @sensitivePaths
  if settings.root.len > 0:
    paths.add settings.root
  let clean = redact(message, paths)
  let tag = case level
            of llError: "ERROR"
            of llWarn: "WARN"
            of llInfo: "INFO"
            of llDebug: "DEBUG"
  let line = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'") & " [" & tag & "] " &
             scope & ": " & clean & "\n"
  acquire(logLock)
  try:
    let p = logPath()
    createDir(p.parentDir)
    rotateIfNeeded(p, maxBytes)
    let f = open(p, fmAppend)
    try:
      f.write(line)
    finally:
      f.close()
  except CatchableError:
    discard
  finally:
    release(logLock)

proc logInfo*(scope, message: string, sensitivePaths: openArray[string] = []) =
  writeLog(llInfo, scope, message, sensitivePaths)

proc logWarn*(scope, message: string, sensitivePaths: openArray[string] = []) =
  writeLog(llWarn, scope, message, sensitivePaths)

proc logError*(scope, message: string, sensitivePaths: openArray[string] = []) =
  writeLog(llError, scope, message, sensitivePaths)

proc writeKnitCrashLog*(stage, detail: string): string =
  ## Write a redacted fatal crash dump to `<dataDir>/crash.log` first, falling
  ## back to `nimi/log.writeCrashLog`.
  var sensitive: seq[string] = @[]
  try:
    let root = loadSettings().root
    if root.len > 0:
      sensitive.add root
  except CatchableError:
    discard
  let cleanDetail = redact(detail, sensitive)
  let stamp = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  let body = stamp & " [FATAL] " & stage & "\n" & cleanDetail & "\n\n"
  try:
    let primary = ensureDataDir() / "crash.log"
    createDir(primary.parentDir)
    let f = open(primary, fmAppend)
    try:
      f.write(body)
    finally:
      f.close()
    return primary
  except CatchableError:
    return nimilog.writeCrashLog(stage, cleanDetail, "knit")
