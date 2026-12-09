## `Shelf.*`, `Worktree.*`, `Git.console`, `External.openTemp`, and `Agent.*` IPC registration.

import std/[algorithm, json, monotimes, os, strutils, times]

import nimi

import ../[agent, gitops, store, types]
import ./common

# --- shelf -----------------------------------------------------------------

proc shelfDir(repoPath: string): string =
  let gitDir = gitDirOf(repoPath)
  let base = if gitDir.len > 0: gitDir else: repoPath / ".git"
  base / "knit" / "shelf"

proc shelfListWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      var items: seq[ShelfItem]
      let dir = shelfDir(path)
      if dirExists(dir):
        for kind, file in walkDir(dir):
          if kind != pcFile or not (file.endsWith(".patch") or file.endsWith(".diff")):
            continue
          var files = 0
          var text = ""
          try:
            text = readFile(file)
          except CatchableError:
            discard
          for line in text.splitLines():
            if line.startsWith("diff --git "):
              inc files
          let mtime = getLastModificationTime(file)
          let stamp = mtime.toUnix * 1000
          items.add ShelfItem(
            id: file, kind: "patch", name: file.lastPathPart,
            subtitle: $files & " 个文件 · " & mtime.format("MM-dd HH:mm"),
            path: file, epochMs: stamp)
      let stashes = stashList(path)
      if stashes.code == 0:
        for line in stashes.output.splitLines():
          let parts = line.split('\x1f')
          if parts.len < 3:
            continue
          var stamp: int64 = 0
          try:
            stamp = parseInt(parts[2]).int64 * 1000
          except ValueError:
            stamp = 0
          items.add ShelfItem(id: parts[0], kind: "stash", name: parts[1],
                              subtitle: "stash · " & parts[0], path: "",
                              epochMs: stamp)
      items.sort(proc(a, b: ShelfItem): int = cmp(b.epochMs, a.epochMs))
      result = limited(okEnvelope(toJson(items)), "Shelf 列表")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc shelfSaveWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      let dir = shelfDir(path)
      createDir(dir)
      let file = dir / ($getTime().toUnix & "-" & $getMonoTime().ticks & ".patch")
      withWrite(path):
        result = writeOk(writeWorkdirPatch(path, file), %*{"file": file})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc shelfStashPushWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      var msg = optStr(node, "message").strip()
      if msg.len == 0:
        msg = "knit stash " & now().format("MM-dd HH:mm")
      discard context.isCancelled
      withWrite(path):
        let res = stashPush(path, msg)
        if res.code == 0 and "No local changes to save" in res.output:
          return errEnvelope("git", "工作区没有可 Stash 的本地改动")
        result = writeOk(res, %*{"message": msg})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc shelfApplyWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let id = optStr(node, "id")
      let pop = optBool(node, "pop")
      discard context.isCancelled
      if id.startsWith("stash@{"):
        withWrite(path):
          result = writeOk(if pop: stashPop(path, id) else: stashApply(path, id))
      else:
        let dir = pathKey(shelfDir(path))
        let target = normalizedPath(id)
        if pathKey(target.parentDir()) != dir or
            not (target.endsWith(".patch") or target.endsWith(".diff")):
          return errEnvelope("internal", "拒绝应用 shelf 之外的 patch")
        withWrite(path):
          let applied = applyPatchFile(path, target)
          if applied.code == 0 and pop:
            try: removeFile(target)
            except CatchableError: discard
          result = writeOk(applied)
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc shelfDropWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let id = optStr(node, "id")
      discard context.isCancelled
      if id.startsWith("stash@{"):
        withWrite(path):
          result = writeOk(runGit(path, ["stash", "drop", id]))
      else:
        let dir = pathKey(shelfDir(path))
        let target = normalizedPath(id)
        if pathKey(target.parentDir()) != dir or
            not (target.endsWith(".patch") or target.endsWith(".diff")):
          return errEnvelope("internal", "拒绝删除 shelf 之外的文件")
        try:
          removeFile(target)
          result = okEnvelope(%*{"ok": true})
        except CatchableError as e:
          result = errEnvelope("internal", e.msg)
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc shelfImportWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let source = optStr(node, "source")
      if not fileExists(source):
        return errEnvelope("notFound", "patch 文件不存在")
      discard context.isCancelled
      let dir = shelfDir(path)
      createDir(dir)
      let (_, stem, rawExt) = splitFile(source.lastPathPart)
      let ext = if rawExt in [".patch", ".diff"]: rawExt else: ".patch"
      let baseName = if stem.len > 0: stem else: "imported"
      var target = dir / (baseName & ext)
      var suffix = 1
      while fileExists(target):
        target = dir / (baseName & "-" & $suffix & ext)
        inc suffix
      copyFile(source, target)
      result = okEnvelope(%*{"file": target})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc shelfStatWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let id = optStr(node, "id")
      discard context.isCancelled
      let res = if id.startsWith("stash@{"):
                  runGit(path, ["stash", "show", "--stat", id])
                else:
                  runGit(path, ["apply", "--stat", id])
      var text = res.output & res.error
      if text.len > 20_000:
        text = text[0 ..< 20_000] & "…"
      result = okEnvelope(%*{"text": text})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

# --- misc host actions -----------------------------------------------------

proc openTempWork(args: string, context: IpcCallContext): string =
  ## `git show <hash>:<path>` → temp file; the page then calls Shell.openFile.
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let hash = optStr(node, "hash")
      let file = optStr(node, "file")
      if hash.len == 0 or file.len == 0:
        return errEnvelope("internal", "缺少 hash / file")
      discard context.isCancelled
      let res = showFileAt(path, hash, file)
      if res.code != 0:
        return gitError("git", res)
      let dir = getTempDir() / "knit-open"
      createDir(dir)
      let safeName = file.replace('/', '_').replace('\\', '_')
                       .replace(':', '_').replace('*', '_').replace('?', '_')
      let target = dir / (hash[0 ..< min(7, hash.len)] & "-" & safeName)
      writeFile(target, res.output)
      result = okEnvelope(%*{"path": target})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc agentConfigWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      discard args
      discard context.isCancelled
      let path = agent.ensureDefaultConfig()
      var data = agent.configJson()
      data["configPath"] = %path
      result = okEnvelope(data)
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc consoleWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      discard args
      discard context.isCancelled
      var arr = newJArray()
      for entry in consoleEntries():
        var detail = entry.detail
        if detail.len > 300:
          detail = detail[0 ..< 300]
        arr.add %*{"cmd": entry.cmd, "ms": entry.ms, "ok": entry.ok,
                   "detail": detail}
      result = limited(okEnvelope(%*{"commands": arr}), "Console")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc readHandId(wtPath: string): string =
  let gd = gitDirOf(wtPath)
  if gd.len == 0:
    return ""
  let p = gd / "knit" / "hand.json"
  if not fileExists(p):
    return ""
  try:
    let node = parseFile(p)
    result = node{"handId"}.getStr("")
  except CatchableError:
    result = ""

proc newHandId(): string =
  const chars = "0123456789abcdefghijklmnopqrstuvwxyz"
  let h = sha1Hex(nextTokenSeed())
  result = "h"
  for i in 0 ..< 6:
    let v = (ord(h[i * 2]) * 16 + ord(h[i * 2 + 1])) mod chars.len
    result.add chars[v]

proc worktreeListWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      let res = listWorktrees(path)
      if res.code != 0:
        return gitError("git", res)
      var items = newJArray()
      var current: JsonNode
      var idx = 0
      for line in res.output.splitLines():
        if line.startsWith("worktree "):
          if current != nil:
            items.add current
          let wtPath = types.normalizePath(line["worktree ".len .. ^1])
          let hid = readHandId(wtPath)
          current = %*{"path": wtPath,
                       "branch": newJNull(), "head": "", "locked": false,
                       "handId": (if hid.len > 0: %hid else: newJNull()),
                       "isMain": (idx == 0)}
          inc idx
        elif current != nil and line.startsWith("HEAD "):
          current["head"] = %line["HEAD ".len .. ^1]
        elif current != nil and line.startsWith("branch "):
          var b = line["branch ".len .. ^1]
          if b.startsWith("refs/heads/"):
            b = b["refs/heads/".len .. ^1]
          current["branch"] = %b
        elif current != nil and line.startsWith("locked"):
          current["locked"] = %true
      if current != nil:
        items.add current
      result = okEnvelope(%*{"worktrees": items})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc worktreeAddWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let branch = optStr(node, "branch").strip()
      if branch.len == 0:
        return errEnvelope("internal", "分支名不能为空")
      let startPoint = optStr(node, "startPoint", "HEAD").strip()
      var dir = optStr(node, "dir").strip()
      let handId = newHandId()
      if dir.len == 0:
        # docs/05 §1: <root>/.knit/hands/<repo>-<handId>/
        let settings = loadSettings()
        let baseRoot = if settings.root.len > 0 and dirExists(settings.root):
                         settings.root
                       else:
                         path.parentDir
        let repoName = path.lastPathPart
        dir = types.normalizePath(baseRoot / ".knit" / "hands" / (repoName & "-" & handId))
      else:
        dir = types.normalizePath(dir)
      createDir(dir.parentDir)
      discard context.isCancelled
      var res: GitResult
      withWrite(path):
        res = addWorktree(path, dir, branch, if startPoint.len > 0: startPoint else: "HEAD")
      if res.code != 0:
        return gitError("git", res)
      let gd = gitDirOf(dir)
      if gd.len > 0:
        try:
          createDir(gd / "knit")
          writeJsonAtomic(gd / "knit" / "hand.json", %*{
            "handId": handId,
            "branch": branch,
            "createdAt": getTime().toUnix * 1000,
            "worktreePath": dir,
          })
        except CatchableError:
          discard
      result = okEnvelope(%*{"ok": true, "path": dir, "branch": branch, "handId": handId})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc worktreeRemoveWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let wtPath = optStr(node, "worktreePath").strip()
      if wtPath.len == 0:
        return errEnvelope("internal", "缺少 worktreePath")
      discard context.isCancelled
      withWrite(path):
        result = writeOk(removeWorktree(path, wtPath))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc worktreePruneWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      withWrite(path):
        result = writeOk(pruneWorktrees(path))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc registerShelfWorktreeMiscServices*() =
  bindBackgroundService("Shelf", [
    backgroundMethod("list", shelfListWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("save", shelfSaveWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 30_000),
    backgroundMethod("stashPush", shelfStashPushWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("apply", shelfApplyWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("drop", shelfDropWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("import", shelfImportWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("stat", shelfStatWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
  ])
  bindBackgroundService("Git", [
    backgroundMethod("console", consoleWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 5_000),
  ])
  bindBackgroundService("Agent", [
    backgroundMethod("config", agentConfigWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 5_000),
    backgroundMethod("start", agent.startWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 0),
    backgroundMethod("write", agent.writeWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 5_000),
    backgroundMethod("stop", agent.stopWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 5_000),
    backgroundMethod("restore", agent.restoreWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 60_000),
  ])
  bindBackgroundService("External", [
    backgroundMethod("openTemp", openTempWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
  ])
  bindBackgroundService("Worktree", [
    backgroundMethod("list", worktreeListWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 10_000),
    backgroundMethod("add", worktreeAddWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("remove", worktreeRemoveWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("prune", worktreePruneWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 30_000),
  ])
