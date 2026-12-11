## Shared IPC payload decoders, 250 KB size guard, git error mapping,
## and 64-stripe per-repo write serialisation.

import std/[json, locks, monotimes, os, strutils, times]

import ../[gitops, types]

# --- argument helpers ------------------------------------------------------

proc payload*(args: string): JsonNode =
  let raw = parseJson(args)
  var inner: JsonNode
  if raw.kind == JArray:
    if raw.len == 0:
      return newJObject()
    inner = raw[0]
  else:
    inner = raw
  if inner.kind == JString:
    inner = parseJson(inner.getStr())
  if inner.kind != JObject:
    return newJObject()
  inner

proc optStr*(node: JsonNode, key: string, dflt = ""): string =
  if node.hasKey(key) and node[key].kind == JString:
    node[key].getStr(dflt)
  else:
    dflt

proc optInt*(node: JsonNode, key: string, dflt: int): int =
  if node.hasKey(key) and node[key].kind == JInt:
    node[key].getInt(dflt)
  else:
    dflt

proc optBool*(node: JsonNode, key: string, dflt = false): bool =
  if node.hasKey(key) and node[key].kind == JBool:
    node[key].getBool(dflt)
  else:
    dflt

proc strListArg*(node: JsonNode, key: string): seq[string] =
  result = @[]
  if node.hasKey(key) and node[key].kind == JArray:
    for item in node[key]:
      result.add item.getStr("")

proc limited*(text, what: string): string =
  ## Hard ceiling from AGENTS.md #3; the page must never receive one huge JSON
  ## blob through the bridge.
  if text.len <= 250_000:
    text
  else:
    errEnvelope("internal", what & "结果过大（>250 KB），请缩小范围")

proc requirePath*(node: JsonNode): string =
  result = optStr(node, "path")
  if result.len == 0:
    result = optStr(node, "repoPath")

# --- error mapping ---------------------------------------------------------

proc gitError*(kind: string, res: GitResult): string =
  ## docs/04 §7: map stderr to a stable kind and a Chinese message.
  if res.timedOut:
    return errEnvelope("timeout", "操作超时，已中止")
  let raw = if res.error.strip().len > 0: res.error.strip() else: res.output.strip()
  let low = raw.toLowerAscii
  var mapped = kind
  var message = raw
  var hint = ""
  if "not a git repository" in low:
    mapped = "notRepo"
    message = "这个目录不是 git 仓库"
  elif "index.lock" in low or "unable to create" in low or "lock file" in low:
    mapped = "busy"
    message = "另一个 git 进程正在操作，稍后重试"
  elif "authentication failed" in low or "terminal prompts disabled" in low or
      "permission denied (publickey)" in low:
    mapped = "auth"
    message = "凭据失效，请在终端执行一次 git fetch 重新登录"
  elif "conflict" in low or "unmerged" in low:
    mapped = "conflict"
    message = "存在冲突，先解决后再操作"
  elif "permission denied" in low or "eacces" in low:
    mapped = "internal"
    message = "没有权限访问该文件"
  elif raw.len == 0:
    message = "git 失败（退出码 " & $res.code & "）"
  if mapped == "git" and raw.len > 0:
    message = raw.splitLines()[^1]
    if message.len > 300:
      message = message[0 ..< 300]
    hint = "详情见 Console"
  if message.len == 0:
    message = "git 失败（退出码 " & $res.code & "）"
  errEnvelope(mapped, message, hint)

proc writeOk*(res: GitResult, extra: JsonNode = nil): string =
  if res.code != 0:
    return gitError("git", res)
  if extra == nil:
    okEnvelope(%*{"ok": true})
  else:
    okEnvelope(extra)

# --- per-repo write serialisation (docs/03 §2) -----------------------------
# Striped static lock array: zero GC allocations across threads (--mm:refc safe).

const RepoLockStripes = 64
var repoLocks*: array[RepoLockStripes, Lock]
for i in 0 ..< RepoLockStripes:
  initLock(repoLocks[i])

proc lockIndexForRepo*(repoPath: string): int =
  let key = when defined(windows): normalizePath(repoPath).toLowerAscii()
            else: normalizePath(repoPath)
  var h: uint64 = 14695981039346656037'u64
  for ch in key:
    h = (h xor uint64(ord(ch))) * 1099511628211'u64
  int(h mod uint64(RepoLockStripes))

template withWrite*(repoPath: string, body: untyped): untyped =
  block:
    let stripe = lockIndexForRepo(repoPath)
    acquire(repoLocks[stripe])
    try:
      body
    finally:
      release(repoLocks[stripe])

proc readRepo*(path: string): string =
  if path.len == 0:
    return errEnvelope("internal", "缺少 path 参数")
  if not dirExists(path):
    return errEnvelope("notFound", "仓库路径不存在：" & path)
  if gitDirOf(path).len == 0:
    return errEnvelope("notRepo", "这个目录不是 git 仓库")
  ""

proc shelfDir*(repoPath: string): string =
  ## `<git-dir>/knit/shelf`: patches exported by Knit, visible in the Shelf view.
  let gitDir = gitDirOf(repoPath)
  let base = if gitDir.len > 0: gitDir else: repoPath / ".git"
  base / "knit" / "shelf"

var tokenCounterLock: Lock
var tokenCounter = 0
initLock(tokenCounterLock)

proc nextTokenSeed*(): string =
  acquire(tokenCounterLock)
  inc tokenCounter
  let n = tokenCounter
  release(tokenCounterLock)
  $getTime().toUnix & ":" & $getMonoTime().ticks & ":" & $n
