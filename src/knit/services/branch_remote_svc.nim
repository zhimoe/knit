## `Branch.*`, `Tag.*`, and `Remote.*` background IPC handlers.

import std/[json, strutils]

import nimi

import ../[gitops, store, types]
import ./common

# --- daily branch & remote operations --------------------------------------

proc branchFetchWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0: return bad
      discard context.isCancelled
      withWrite(path):
        result = writeOk(fetchAll(path))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc branchPullWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0: return bad
      let rebase = optBool(node, "rebase")
      discard context.isCancelled
      var res: GitResult
      withWrite(path):
        res = pullCurrent(path, rebase)
      let conflicts = mergeConflicts(path)
      if res.code != 0 and conflicts.len > 0:
        return okEnvelope(%*{"ok": true, "conflict": true, "conflicts": strArr(conflicts)})
      result = limited(writeOk(res, %*{"ok": true, "conflict": false,
        "output": truncateUtf8(res.output.strip(), 32_000)}), "Pull 输出")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc branchCheckoutWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0: return bad
      let target = optStr(node, "target")
      discard context.isCancelled
      withWrite(path):
        result = writeOk(checkoutBranch(path, target))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc branchCreateWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0: return bad
      let name = optStr(node, "name")
      let startPoint = optStr(node, "startPoint", "HEAD")
      let checkout = optBool(node, "checkout", true)
      discard context.isCancelled
      withWrite(path):
        result = writeOk(createBranch(path, name, startPoint, checkout))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc branchDeleteWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0: return bad
      let name = optStr(node, "name")
      let force = optBool(node, "force")
      let settings = loadSettings()
      discard context.isCancelled
      withWrite(path):
        result = writeOk(deleteBranch(path, name, force, settings.protectedBranches))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc branchMergeWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0: return bad
      let branch = optStr(node, "branch")
      discard context.isCancelled
      var res: GitResult
      withWrite(path):
        res = mergeBranch(path, branch)
      let conflicts = mergeConflicts(path)
      if res.code != 0 and (conflicts.len > 0 or mergeInProgress(path)):
        return okEnvelope(%*{"ok": true, "conflict": true, "conflicts": strArr(conflicts)})
      result = limited(writeOk(res, %*{"ok": true, "conflict": false,
        "output": truncateUtf8(res.output.strip(), 32_000)}), "Pull 输出")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc branchMergeAbortWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0: return bad
      discard context.isCancelled
      withWrite(path):
        result = writeOk(mergeAbort(path))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc branchRenameWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0: return bad
      let oldName = optStr(node, "oldName")
      let newName = optStr(node, "newName")
      let settings = loadSettings()
      discard context.isCancelled
      withWrite(path):
        result = writeOk(renameBranch(path, oldName, newName, settings.protectedBranches))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc branchDeleteRemoteWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0: return bad
      let remoteRef = optStr(node, "remoteRef")
      let settings = loadSettings()
      discard context.isCancelled
      withWrite(path):
        result = writeOk(deleteRemoteBranch(path, remoteRef, settings.protectedBranches))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc branchRebaseWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0: return bad
      let onto = optStr(node, "onto")
      discard context.isCancelled
      var res: GitResult
      withWrite(path):
        res = rebaseOntoBranch(path, onto)
      let conflicts = mergeConflicts(path)
      let state = rebaseState(path)
      if res.code != 0 and (conflicts.len > 0 or state.inProgress):
        return okEnvelope(%*{"ok": true, "conflict": true, "conflicts": strArr(conflicts)})
      result = limited(writeOk(res, %*{"ok": true, "conflict": false,
        "output": truncateUtf8(res.output.strip(), 32_000)}), "Pull 输出")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc branchOpActionWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0: return bad
      let op = optStr(node, "op")
      let action = optStr(node, "action")
      discard context.isCancelled
      var res: GitResult
      withWrite(path):
        res = repoOpAction(path, op, action)
      let conflicts = mergeConflicts(path)
      if res.code != 0 and conflicts.len > 0:
        return okEnvelope(%*{"ok": true, "conflict": true, "conflicts": strArr(conflicts)})
      result = writeOk(res, %*{"ok": true, "conflict": false})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc branchPushWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      withWrite(path):
        result = writeOk(pushCurrent(path, optBool(node, "includeTags")))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc tagCreateWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      withWrite(path):
        result = writeOk(createTag(path, optStr(node, "name"),
                                   optStr(node, "target", "HEAD"),
                                   optStr(node, "message")))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc tagDeleteWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      withWrite(path):
        result = writeOk(deleteTag(path, optStr(node, "name"),
                                   optBool(node, "deleteRemote")))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc tagPushWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      withWrite(path):
        result = writeOk(pushTag(path, optStr(node, "name")))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc remoteListWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      var arr = newJArray()
      for r in listRemotes(path):
        arr.add %*{"name": r.name, "fetchUrl": r.fetchUrl, "pushUrl": r.pushUrl}
      result = okEnvelope(%*{"remotes": arr})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc remoteAddWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      withWrite(path):
        result = writeOk(addRemote(path, optStr(node, "name"), optStr(node, "url")))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc remoteSetUrlWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      withWrite(path):
        result = writeOk(setRemoteUrl(path, optStr(node, "name"), optStr(node, "url")))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc remoteRemoveWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      withWrite(path):
        result = writeOk(removeRemote(path, optStr(node, "name")))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc registerBranchRemoteServices*() =
  bindBackgroundService("Branch", [
    backgroundMethod("fetch", branchFetchWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 300_000),
    backgroundMethod("pull", branchPullWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 300_000),
    backgroundMethod("push", branchPushWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 300_000),
    backgroundMethod("checkout", branchCheckoutWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("create", branchCreateWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("delete", branchDeleteWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 60_000),
    backgroundMethod("merge", branchMergeWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("mergeAbort", branchMergeAbortWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("rename", branchRenameWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 60_000),
    backgroundMethod("deleteRemote", branchDeleteRemoteWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 300_000),
    backgroundMethod("rebase", branchRebaseWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("opAction", branchOpActionWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
  ])
  bindBackgroundService("Tag", [
    backgroundMethod("create", tagCreateWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 30_000),
    backgroundMethod("delete", tagDeleteWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("push", tagPushWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 300_000),
  ])
  bindBackgroundService("Remote", [
    backgroundMethod("list", remoteListWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 15_000),
    backgroundMethod("add", remoteAddWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 30_000),
    backgroundMethod("setUrl", remoteSetUrlWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 30_000),
    backgroundMethod("remove", remoteRemoveWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 30_000),
  ])
