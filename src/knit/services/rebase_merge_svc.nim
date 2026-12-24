## `Merge.*` and `Rebase.*` background IPC handlers.

import std/json

import nimi

import ../[gitops, merge, types]
import ./common

# --- merge -----------------------------------------------------------------

proc mergeStateWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let file = optStr(node, "file")
      if file.len == 0:
        return errEnvelope("internal", "缺少 file")
      discard context.isCancelled
      result = limited(okEnvelope(toJson(mergeStateOf(path, file))), "合并文件")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc mergeResolveWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let file = optStr(node, "file")
      let resolved = optStr(node, "resolved")
      discard context.isCancelled
      withWrite(path):
        result = writeOk(writeResolution(path, file, resolved))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc mergeResolveSideWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      withWrite(path):
        result = writeOk(resolveConflictSide(path, optStr(node, "file"),
                                             optStr(node, "side")))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

# --- interactive rebase -----------------------------------------------------

proc rebaseStateJson(st: RebaseStateInfo): JsonNode =
  %*{
    "inProgress": st.inProgress,
    "headName": st.headName,
    "msgNum": st.msgNum,
    "end": st.endNum,
    "onto": st.onto,
    "conflicts": strArr(st.conflicts),
  }

proc rebasePlanWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let onto = optStr(node, "onto")
      discard context.isCancelled
      let items = rebasePlan(path, onto)
      var arr = newJArray()
      for item in items:
        arr.add %*{
          "hash": item.hash,
          "shortHash": item.shortHash,
          "subject": item.subject,
          "author": item.author,
          "action": item.action,
        }
      result = limited(okEnvelope(%*{"commits": arr, "onto": onto}), "rebase 计划")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc rebaseStateWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      result = okEnvelope(rebaseStateJson(rebaseState(path)))
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc rebaseStartWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let onto = optStr(node, "onto")
      var todo: seq[RebaseTodoItem]
      if node.hasKey("todo") and node["todo"].kind == JArray:
        for item in node["todo"]:
          todo.add RebaseTodoItem(
            action: item{"action"}.getStr("pick"),
            hash: item{"hash"}.getStr(""),
            shortHash: item{"shortHash"}.getStr(""),
            subject: item{"subject"}.getStr(""),
            author: item{"author"}.getStr(""),
            message: item{"message"}.getStr(""),
          )
      discard context.isCancelled
      var res: GitResult
      withWrite(path):
        res = rebaseStart(path, onto, todo)
      let st = rebaseState(path)
      if res.code != 0 and st.inProgress:
        return okEnvelope(%*{"ok": true, "conflict": true, "state": rebaseStateJson(st)})
      result = writeOk(res, %*{"ok": true, "conflict": false, "state": rebaseStateJson(st)})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc rebaseActionWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let op = optStr(node, "op")
      discard context.isCancelled
      var res: GitResult
      withWrite(path):
        case op
        of "continue": res = rebaseContinue(path)
        of "abort": res = rebaseAbort(path)
        of "skip": res = rebaseSkip(path)
        else: return errEnvelope("internal", "未知 rebase 操作：" & op)
      let st = rebaseState(path)
      if res.code != 0 and st.inProgress:
        return okEnvelope(%*{"ok": true, "conflict": true, "state": rebaseStateJson(st)})
      result = writeOk(res, %*{"ok": true, "conflict": false, "state": rebaseStateJson(st)})
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc registerRebaseMergeServices*() =
  bindBackgroundService("Merge", [
    backgroundMethod("state", mergeStateWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("resolve", mergeResolveWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("resolveSide", mergeResolveSideWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 30_000),
  ])
  bindBackgroundService("Rebase", [
    backgroundMethod("plan", rebasePlanWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("state", rebaseStateWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 10_000),
    backgroundMethod("start", rebaseStartWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
    backgroundMethod("action", rebaseActionWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 120_000),
  ])
