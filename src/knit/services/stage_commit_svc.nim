## `Stage.*` and `Commit.*` background IPC handlers.

import std/[json, os, strutils]

import nimi

import ../[gitops, store, types]
import ./common

# --- stage / commit --------------------------------------------------------

proc stageHunkWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let patch = optStr(node, "patch")
      if patch.len == 0:
        return errEnvelope("internal", "缺少 patch")
      discard context.isCancelled
      withWrite(path):
        result = writeOk(applyCachedPatch(path, patch,
                                          optBool(node, "reverse")))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc stageFilesWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let files = strListArg(node, "files")
      discard context.isCancelled
      withWrite(path):
        result = writeOk(stageFiles(path, files, optBool(node, "staged")))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc discardWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let files = strListArg(node, "files")
      discard context.isCancelled
      withWrite(path):
        result = writeOk(discardFiles(path, files, strListArg(node, "directDeletes"),
                                      checkDeletes = true))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc commitWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let message = optStr(node, "message")
      if message.strip().len == 0:
        return errEnvelope("internal", "提交信息不能为空")
      let settings = loadSettings()
      let noVerify = optBool(node, "noVerify") and settings.allowNoVerify
      discard context.isCancelled
      var res: GitResult
      withWrite(path):
        res = commitStaged(path, message, optBool(node, "amend"), noVerify)
      if res.code != 0:
        return gitError("git", res)
      var pushError = ""
      if optBool(node, "push"):
        var pushed: GitResult
        withWrite(path):
          pushed = pushCurrent(path)
        if pushed.code != 0:
          let raw = if pushed.error.strip().len > 0: pushed.error.strip()
                    else: pushed.output.strip()
          pushError = if raw.len > 0: raw.splitLines()[^1] else: "推送失败"
      let head = runGit(path, ["rev-parse", "HEAD"])
      let hash = if head.code == 0: head.output.strip() else: ""
      var output = res.output
      if output.len > 8000:
        output = output[0 ..< 8000] & "…"
      result = okEnvelope(%*{"hash": hash, "output": output,
                             "pushError": pushError})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc discardHunkWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let patch = optStr(node, "patch")
      if patch.len == 0:
        return errEnvelope("internal", "缺少 patch")
      discard context.isCancelled
      withWrite(path):
        result = writeOk(applyWorkdirPatch(path, patch, reverse = true))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc pushForceWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let settings = loadSettings()
      discard context.isCancelled
      withWrite(path):
        result = writeOk(pushForceWithLease(path, settings.protectedBranches))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc cherryPickWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let hashes = strListArg(node, "hashes")
      let hash = optStr(node, "hash")
      discard context.isCancelled
      withWrite(path):
        if hashes.len > 0:
          result = writeOk(cherryPickMany(path, hashes))
        else:
          result = writeOk(cherryPick(path, hash))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc revertWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let hash = optStr(node, "hash")
      discard context.isCancelled
      var res: GitResult
      withWrite(path):
        res = revertCommit(path, hash)
      if res.code == 0 and activeRepoOp(path) == "revert":
        # `revert --no-commit` leaves the commit pending; the user already
        # confirmed this action, so finish it with Git's generated message.
        var cont: GitResult
        withWrite(path):
          cont = repoOpAction(path, "revert", "continue")
        if cont.code != 0:
          return gitError("git", cont)
      result = writeOk(res)
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc patchWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let hash = optStr(node, "hash")
      # The UI labels this action "导出 Patch 到 Shelf"; write into the repo's
      # Shelf directory so the result is immediately visible and applicable.
      let outDir = shelfDir(path)
      createDir(outDir)
      discard context.isCancelled
      var res: GitResult
      withWrite(path):
        res = createPatch(path, hash, outDir)
      if res.code != 0:
        return gitError("git", res)
      let produced = res.output.strip().splitLines()
      let file = if produced.len > 0: produced[^1] else: ""
      result = okEnvelope(%*{"ok": true, "file": file})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc registerStageCommitServices*() =
  bindBackgroundService("Stage", [
    backgroundMethod("hunk", stageHunkWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("files", stageFilesWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("discard", discardWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("discardHunk", discardHunkWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 30_000),
  ])
  bindBackgroundService("Commit", [
    backgroundMethod("create", commitWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("cherryPick", cherryPickWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("revert", revertWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("patch", patchWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 30_000),
    backgroundMethod("pushForce", pushForceWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 300_000),
  ])
