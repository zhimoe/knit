## `Repo.*` background IPC handlers and 8-way concurrent `statusBatch` pool.

import std/[json, locks, monotimes, os, strutils, times]

import nimi

import ../[gitops, index, store, types]
import ./common

# --- Repo.scan -------------------------------------------------------------

proc scanWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let root = optStr(node, "root")
      let extraRoots = strListArg(node, "extraRoots")
      if root.len == 0 and extraRoots.len == 0:
        var empty = newJObject()
        empty["repos"] = newJArray()
        empty["scanned"] = %0
        empty["skipped"] = %0
        empty["reusedDirs"] = %0
        empty["ms"] = %0
        return okEnvelope(empty)
      let globs = strListArg(node, "excludeGlobs")
      let depth = optInt(node, "scanDepth", 2)
      let started = getMonoTime()
      let prev = loadIndexFull(root)
      let res = scanWorkspace(root, extraRoots, globs, depth, prev)
      saveIndex(root, res.repos, res.dirMtimes, res.dirSubdirs, globs, depth)
      var data = newJObject()
      data["repos"] = toJson(res.repos)
      data["scanned"] = %res.scanned
      data["skipped"] = %res.skipped
      data["reusedDirs"] = %res.reusedDirs
      data["ms"] = %((getMonoTime() - started).inMilliseconds)
      result = limited(okEnvelope(data), "仓库扫描")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

# --- Repo.status (8-way concurrent pool) / changes -------------------------

type
  StatusSlot = object
    pathPtr: cstring
    pathLen: int
    jsonPtr: ptr UncheckedArray[char]
    jsonLen: int

  StatusPoolCtx = object
    lock: Lock
    nextIdx: int
    count: int
    cancelled: ptr bool
    callCtx: IpcCallContext
    slots: ptr UncheckedArray[StatusSlot]

proc isPoolCancelled(ctx: ptr StatusPoolCtx): bool {.inline.} =
  ctx.callCtx.isCancelled or (ctx.cancelled != nil and ctx.cancelled[])

proc statusPoolWorker(ctx: ptr StatusPoolCtx) {.thread.} =
  while true:
    if isPoolCancelled(ctx):
      return
    acquire(ctx.lock)
    let idx = ctx.nextIdx
    if idx >= ctx.count:
      release(ctx.lock)
      return
    ctx.nextIdx = idx + 1
    release(ctx.lock)

    if isPoolCancelled(ctx):
      return

    let slot = addr ctx.slots[idx]
    var repoPath = newString(slot.pathLen)
    if slot.pathLen > 0:
      copyMem(addr repoPath[0], slot.pathPtr, slot.pathLen)
    {.cast(gcsafe).}:
      let stripe = lockIndexForRepo(repoPath)
      acquire(repoLocks[stripe])
      var repo: Repo
      try:
        repo = statusOf(repoPath)
      except CatchableError:
        repo = Repo(id: repoId(repoPath), name: repoPath.lastPathPart,
                    path: types.normalizePath(repoPath), ahead: -1, behind: -1,
                    lang: detectRepoLang(repoPath))
      finally:
        release(repoLocks[stripe])
      let encoded = $toJson(repo)
      if encoded.len > 0:
        let buf = cast[ptr UncheckedArray[char]](allocShared(encoded.len))
        copyMem(buf, unsafeAddr encoded[0], encoded.len)
        slot.jsonPtr = buf
        slot.jsonLen = encoded.len

proc statusBatch*(paths: seq[string], cancelled: ptr bool = nil,
                  callCtx: IpcCallContext = IpcCallContext()): seq[JsonNode] =
  ## Run `statusOf` across up to 16 worker threads (docs/01 §4, docs/03 §2).
  if paths.len == 0 or callCtx.isCancelled or (cancelled != nil and cancelled[]):
    return @[]
  if paths.len == 1:
    let stripe = lockIndexForRepo(paths[0])
    acquire(repoLocks[stripe])
    try:
      return @[toJson(statusOf(paths[0]))]
    finally:
      release(repoLocks[stripe])

  var localCancel = false
  let cancelPtr = if cancelled != nil: cancelled else: addr localCancel
  var slots = newSeq[StatusSlot](paths.len)
  for i in 0 ..< paths.len:
    slots[i].pathPtr = paths[i].cstring
    slots[i].pathLen = paths[i].len

  var ctx = StatusPoolCtx(
    nextIdx: 0,
    count: paths.len,
    cancelled: cancelPtr,
    callCtx: callCtx,
    slots: cast[ptr UncheckedArray[StatusSlot]](addr slots[0]),
  )
  initLock(ctx.lock)

  let workers = min(16, paths.len)
  var threads = newSeq[Thread[ptr StatusPoolCtx]](workers)
  for i in 0 ..< workers:
    createThread(threads[i], statusPoolWorker, addr ctx)
  for i in 0 ..< workers:
    joinThread(threads[i])
  deinitLock(ctx.lock)

  result = newSeqOfCap[JsonNode](paths.len)
  for i in 0 ..< slots.len:
    if slots[i].jsonPtr != nil and slots[i].jsonLen > 0:
      var s = newString(slots[i].jsonLen)
      copyMem(addr s[0], slots[i].jsonPtr, slots[i].jsonLen)
      deallocShared(slots[i].jsonPtr)
      try:
        result.add parseJson(s)
      except CatchableError:
        discard

proc statusWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let paths = strListArg(node, "paths")
      let started = getMonoTime()
      if context.isCancelled:
        return errEnvelope("timeout", "状态刷新已取消")
      let nodes = statusBatch(paths, callCtx = context)
      if context.isCancelled:
        return errEnvelope("timeout", "状态刷新已取消")
      var outRepos = newJArray()
      var updated: seq[Repo]
      for rnode in nodes:
        outRepos.add rnode
        var r = Repo(
          id: rnode{"id"}.getStr(""),
          name: rnode{"name"}.getStr(""),
          path: rnode{"path"}.getStr(""),
          detached: rnode{"detached"}.getBool(false),
          head: rnode{"head"}.getStr(""),
          ahead: (if rnode.hasKey("ahead") and rnode["ahead"].kind == JInt: rnode["ahead"].getInt(-1) else: -1),
          behind: (if rnode.hasKey("behind") and rnode["behind"].kind == JInt: rnode["behind"].getInt(-1) else: -1),
          lastCommitAt: rnode{"lastCommitAt"}.getBiggestInt(0).int64,
          lang: rnode{"lang"}.getStr("—"),
          worktreeOf: rnode{"worktreeOf"}.getStr(""),
          handId: rnode{"handId"}.getStr(""),
        )
        if rnode.hasKey("branch") and rnode["branch"].kind == JString:
          r.branch = rnode["branch"].getStr("")
        if rnode.hasKey("dirty") and rnode["dirty"].kind == JObject:
          r.dirty = Dirty(
            staged: rnode["dirty"]{"staged"}.getInt(0),
            unstaged: rnode["dirty"]{"unstaged"}.getInt(0),
            untracked: rnode["dirty"]{"untracked"}.getInt(0),
            conflicted: rnode["dirty"]{"conflicted"}.getInt(0),
          )
        updated.add r
      updateIndexRepos(updated)
      var data = newJObject()
      data["repos"] = outRepos
      data["ms"] = %((getMonoTime() - started).inMilliseconds)
      result = limited(okEnvelope(data), "仓库状态")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc cachedWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let root = optStr(node, "root")
      discard context.isCancelled
      # A cache produced with a different scan depth (e.g. before the v2
      # depth-2 migration) would paint stale repos until the scan finishes.
      let cached = loadIndexFull(root)
      let repos =
        if cached.scanDepth == loadSettings().scanDepth: cached.repos
        else: newSeq[Repo]()
      result = okEnvelope(toJson(repos))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc changesWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      if context.isCancelled:
        return errEnvelope("timeout", "已取消")
      let started = getMonoTime()
      let entries = statusEntries(path)
      let rebase = rebaseState(path)
      var data = newJObject()
      data["files"] = toJson(entries)
      data["opState"] = %activeRepoOp(path)
      data["rebaseInProgress"] = %rebase.inProgress
      data["rebaseMsgNum"] = %rebase.msgNum
      data["rebaseEnd"] = %rebase.endNum
      data["ms"] = %((getMonoTime() - started).inMilliseconds)
      result = limited(okEnvelope(data), "文件列表")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc resetWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let rev = optStr(node, "rev", "HEAD")
      let mode = optStr(node, "mode", "mixed")
      discard context.isCancelled
      withWrite(path):
        result = writeOk(resetTo(path, rev, mode))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc repoCloneWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let url = optStr(node, "url")
      var parentDir = optStr(node, "parentDir")
      if parentDir.len == 0:
        parentDir = loadSettings().root
      let folderName = optStr(node, "folderName")
      discard context.isCancelled
      let (res, dest) = cloneRepo(url, parentDir, folderName)
      if res.code != 0:
        return gitError("git", res)
      result = okEnvelope(%*{"ok": true, "path": dest})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc repoInitWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      var dir = optStr(node, "dir").strip()
      let name = optStr(node, "name").strip()
      if dir.len == 0 and name.len > 0:
        dir = loadSettings().root / name
      elif dir.len > 0 and name.len > 0 and dir.lastPathPart != name:
        dir = dir / name
      let branch = optStr(node, "branch", "main")
      discard context.isCancelled
      let (res, dest) = initRepo(dir, branch)
      if res.code != 0:
        return gitError("git", res)
      result = okEnvelope(%*{"ok": true, "path": dest})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc addGitignoreWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      withWrite(path):
        result = writeOk(addGitignorePattern(path, optStr(node, "pattern")))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc getIdentityWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      let id = getGitIdentity(path)
      result = okEnvelope(%*{"name": id.name, "email": id.email})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc setIdentityWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      withWrite(path):
        result = writeOk(setGitIdentity(path, optStr(node, "name"),
                                        optStr(node, "email"),
                                        optBool(node, "global")))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc registerRepoService*() =
  bindBackgroundService("Repo", [
    backgroundMethod("scan", scanWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 60_000),
    backgroundMethod("status", statusWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 30_000),
    backgroundMethod("cached", cachedWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 5_000),
    backgroundMethod("changes", changesWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 30_000),
    backgroundMethod("reset", resetWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("clone", repoCloneWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 300_000),
    backgroundMethod("init", repoInitWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 30_000),
    backgroundMethod("addGitignore", addGitignoreWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 10_000),
    backgroundMethod("getIdentity", getIdentityWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 10_000),
    backgroundMethod("setIdentity", setIdentityWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 15_000),
  ])
