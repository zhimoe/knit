## `Log.*`, `Diff.*` (with chunked blob protocol), and `Blame.*` IPC handlers.

import std/[json, locks, monotimes, os, strutils, tables, times]

import nimi

import ../[diff, gitnative, gitops, store, types]
import ./common

# --- bounded response cache ------------------------------------------------
# Successful responses are immutable for a given content key: Log.list keys
# include a content fingerprint of HEAD + refs, commit file/diff keys include
# the commit hash (Git objects are content-addressed). Large diffs with blob
# tokens are never cached because their temp files expire.

const ResponseCacheMaxEntries = 128

var
  respCacheLock: Lock
  respCache: Table[string, string]
initLock(respCacheLock)

proc responseCacheGet(key: string, value: var string): bool =
  acquire(respCacheLock)
  if respCache.hasKey(key):
    value = respCache[key]
    result = true
  release(respCacheLock)

proc responseCachePut(key, value: string) =
  if key.len == 0 or value.len > 260_000:
    return
  acquire(respCacheLock)
  if respCache.len >= ResponseCacheMaxEntries and not respCache.hasKey(key):
    respCache.clear()
  respCache[key] = value
  release(respCacheLock)

proc isOkResponse(res: string): bool =
  res.startsWith("{\"ok\":true")

proc bit(b: bool): char =
  if b: '1' else: '0'

proc isFullHash(s: string): bool =
  if s.len != 40:
    return false
  for c in s:
    if c notin {'0'..'9', 'a'..'f', 'A'..'F'}:
      return false
  true

# --- Log.list / files / refs ----------------------------------------------

proc logWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let limit = optInt(node, "limit", 200)
      let branch = optStr(node, "branch")
      let allBranches = optBool(node, "all")
      let filterPath = optStr(node, "filterPath")
      let cursor = optStr(node, "cursor")
      let pickaxe = optStr(node, "pickaxe")
      let pickaxeRegex = optBool(node, "pickaxeRegex")
      let offset = optInt(node, "offset", -1)
      let author = optStr(node, "author")
      let since = optStr(node, "since")
      let query = optStr(node, "query")
      if context.isCancelled:
        return errEnvelope("timeout", "已取消")
      let stamp = repoStateFingerprint(path)
      let cacheKey =
        if stamp.ok:
          "log\0" & path & "\0" & stamp.fp & "\0" & $limit & "\0" &
            branch & "\0" & bit(allBranches) & "\0" & filterPath & "\0" &
            cursor & "\0" & pickaxe & "\0" & bit(pickaxeRegex) & "\0" &
            $offset & "\0" & author & "\0" & since & "\0" & query
        else: ""
      var cached = ""
      if cacheKey.len > 0 and responseCacheGet(cacheKey, cached):
        return cached
      let started = getMonoTime()
      let page = logPage(path, limit, branch, allBranches, filterPath, cursor,
                         pickaxe, pickaxeRegex, offset, author, since, query)
      var data = newJObject()
      data["commits"] = toJson(page.commits)
      data["hasMore"] = %page.hasMore
      if page.nextCursor.len > 0:
        data["nextCursor"] = %page.nextCursor
      data["ms"] = %((getMonoTime() - started).inMilliseconds)
      result = limited(okEnvelope(data), "提交列表")
      if cacheKey.len > 0 and isOkResponse(result):
        responseCachePut(cacheKey, result)
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc filesWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let hash = optStr(node, "hash")
      if hash.len == 0:
        return errEnvelope("internal", "缺少 hash")
      if context.isCancelled:
        return errEnvelope("timeout", "已取消")
      let light = optBool(node, "light")
      let cacheKey =
        if isFullHash(hash): "files\0" & path & "\0" & hash & "\0" & bit(light)
        else: ""
      var cached = ""
      if responseCacheGet(cacheKey, cached):
        return cached
      var entries: seq[FileEntry]
      var have = false
      if light:
        let native = commitFilesNative(path, hash, light = true)
        if native.ok:
          entries = native.files
          have = true
      if not have:
        entries = commitFiles(path, hash)
      result = limited(okEnvelope(toJson(entries)), "提交文件列表")
      if isOkResponse(result):
        responseCachePut(cacheKey, result)
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc fileStatsWork(args: string, context: IpcCallContext): string =
  ## Full per-file +/- statistics for a commit, fetched after the light file
  ## list so large commits paint and open their first diff immediately.
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let hash = optStr(node, "hash")
      if hash.len == 0:
        return errEnvelope("internal", "缺少 hash")
      if context.isCancelled:
        return errEnvelope("timeout", "已取消")
      let cacheKey =
        if isFullHash(hash): "stats\0" & path & "\0" & hash else: ""
      var cached = ""
      if cacheKey.len > 0 and responseCacheGet(cacheKey, cached):
        return cached
      let entries = commitFiles(path, hash)
      result = limited(okEnvelope(toJson(entries)), "提交文件统计")
      if cacheKey.len > 0 and isOkResponse(result):
        responseCachePut(cacheKey, result)
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc refsWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      discard context.isCancelled
      var refs = newJArray()
      for (display, typ, target) in refsOf(path):
        refs.add %*{"name": display, "type": typ, "target": target}
      result = limited(okEnvelope(%*{"refs": refs}), "refs")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

# --- diff + chunked blobs --------------------------------------------------

const
  InlineLimit = 240 * 1024
  ChunkSize = 96 * 1024
  PreviewByteBudget = 140 * 1024

proc chunkCount(size: int64): int =
  int((size + ChunkSize - 1) div ChunkSize)

proc readChunk(file: File, size: int64, index: int): string =
  # Align both ends forward to the next UTF-8 boundary. Adjacent requests
  # agree on their shared boundary without scanning the preceding chunks.
  let start = index.int64 * ChunkSize
  let length = int(min(size - start, ChunkSize + 3))
  file.setFilePos(start)
  var buf = newString(length)
  if file.readBuffer(addr buf[0], length) != length:
    raise newException(IOError, "Diff 分块读取不完整")
  proc align(pos: int): int =
    result = pos
    while result < buf.len and (ord(buf[result]) and 0xC0) == 0x80:
      inc result
  buf[align(0) ..< align(min(length, ChunkSize))]

proc blobsDir(): string =
  dataDir() / "blobs"

proc newBlobToken(): string =
  "b" & sha1Hex(nextTokenSeed())[0 ..< 8]

proc cleanOldBlobs() =
  let dir = blobsDir()
  if not dirExists(dir):
    return
  let cutoff = getTime() - initDuration(minutes = 10)
  for kind, path in walkDir(dir):
    if kind == pcFile and path.endsWith(".json"):
      try:
        if getLastModificationTime(path) < cutoff:
          removeFile(path)
      except CatchableError:
        discard

proc diffData(d: DiffFile): string =
  ## Inline small diffs; large ones live in blobs/<token>.json and are pulled
  ## by Diff.chunk (docs/03 §3.2). The preview keeps the first 200 rows.
  let fullNode = toJson(d)
  let text = $fullNode
  if text.len <= InlineLimit:
    return text
  createDir(blobsDir())
  cleanOldBlobs()
  let token = newBlobToken()
  writeFile(blobsDir() / (token & ".json"), text)
  let chunks = chunkCount(text.len)
  var preview: seq[Hunk]
  var rowBudget = 200
  var byteBudget = PreviewByteBudget
  for h in d.hunks:
    if rowBudget <= 0 or byteBudget <= 0:
      break
    var copy = h
    copy.rows = @[]
    for row in h.rows:
      if rowBudget <= 0 or byteBudget <= 0:
        break
      let est = row.text.len + 64
      if est > byteBudget:
        byteBudget = 0
        break
      copy.rows.add row
      dec rowBudget
      byteBudget -= est
    if copy.rows.len > 0:
      preview.add copy
  var trimmed = d
  trimmed.hunks = @[]
  trimmed.truncated = true
  trimmed.token = token
  trimmed.chunks = chunks
  trimmed.previewHunks = preview
  result = $toJson(trimmed)
  # Include JSON escaping, highlight arrays and hunk metadata in the final check.
  if result.len > InlineLimit:
    trimmed.previewHunks = @[]
    result = $toJson(trimmed)

proc diffWork(args: string, context: IpcCallContext): string =
  ## Shared by Diff.commit / Diff.workdir / Diff.context. A present `hash`
  ## selects the commit reader; otherwise it is the index/workdir reader.
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      if context.isCancelled:
        return errEnvelope("timeout", "已取消")
      let file = optStr(node, "file")
      if file.len == 0:
        return errEnvelope("internal", "缺少 file")
      let ignoreWs = optBool(node, "ignoreWhitespace")
      let contextLines = optInt(node, "contextLines", 3)
      let hash = optStr(node, "hash")
      let oldPath = optStr(node, "oldPath")
      let cacheKey =
        if hash.len > 0 and isFullHash(hash):
          "dcommit\0" & path & "\0" & hash & "\0" & file & "\0" & oldPath &
            "\0" & bit(ignoreWs) & "\0" & $contextLines
        else: ""
      var cached = ""
      if cacheKey.len > 0 and responseCacheGet(cacheKey, cached):
        return cached
      var d: DiffFile
      if hash.len > 0:
        d = diffOfCommit(path, hash, file, ignoreWs, contextLines, oldPath)
      else:
        d = diffOfWorkdir(path, file, optBool(node, "staged"),
                          optBool(node, "untracked"), ignoreWs, contextLines)
      if d.path.len == 0:
        d.path = file
      result = limited(okEnvelope(%*{"diff": parseJson(diffData(d))}), "Diff 详情")
      if cacheKey.len > 0 and isOkResponse(result) and "\"token\"" notin result:
        responseCachePut(cacheKey, result)
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc chunkWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let token = optStr(node, "token")
      let index = optInt(node, "index", 0)
      if token.len != 9 or token[0] != 'b' or
          not token.allCharsInSet({'a'..'z', '0'..'9'}):
        return errEnvelope("notFound", "无效的 diff token")
      let path = blobsDir() / (token & ".json")
      if not fileExists(path):
        return errEnvelope("notFound", "diff 分块已过期，请重新打开")
      if context.isCancelled:
        return errEnvelope("timeout", "已取消")
      let file = open(path, fmRead)
      defer: file.close()
      let size = file.getFileSize()
      let count = chunkCount(size)
      if index < 0 or index >= count:
        return errEnvelope("notFound", "分块序号越界")
      var data = newJObject()
      data["index"] = %index
      data["count"] = %count
      data["chunk"] = %readChunk(file, size, index)
      result = limited(okEnvelope(data), "Diff 分块")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc compareFilesWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let baseRev = optStr(node, "base")
      let headRev = optStr(node, "head")
      if baseRev.len == 0 or headRev.len == 0:
        return errEnvelope("internal", "缺少 base 或 head")
      if context.isCancelled:
        return errEnvelope("timeout", "已取消")
      let entries = compareFiles(path, baseRev, headRev)
      result = limited(okEnvelope(toJson(entries)), "提交对比文件列表")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc diffRangeWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let baseRev = optStr(node, "base")
      let headRev = optStr(node, "head")
      let file = optStr(node, "file")
      if baseRev.len == 0 or headRev.len == 0 or file.len == 0:
        return errEnvelope("internal", "缺少对比参数")
      if context.isCancelled:
        return errEnvelope("timeout", "已取消")
      let oldPath = optStr(node, "oldPath")
      let ignoreWs = optBool(node, "ignoreWhitespace")
      let contextLines = optInt(node, "contextLines", 3)
      let cacheKey =
        if isFullHash(baseRev) and isFullHash(headRev):
          "drange\0" & path & "\0" & baseRev & "\0" & headRev &
            "\0" & file & "\0" & oldPath & "\0" & bit(ignoreWs) & "\0" & $contextLines
        else: ""
      var cached = ""
      if cacheKey.len > 0 and responseCacheGet(cacheKey, cached):
        return cached
      var d = diffOfRange(path, baseRev, headRev, file, ignoreWs, contextLines,
                          oldPath)
      if d.path.len == 0:
        d.path = file
      result = limited(okEnvelope(%*{"diff": parseJson(diffData(d))}), "Diff 详情")
      if cacheKey.len > 0 and isOkResponse(result) and "\"token\"" notin result:
        responseCachePut(cacheKey, result)
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc diffImageWork(args: string, context: IpcCallContext): string =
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
      if context.isCancelled:
        return errEnvelope("timeout", "已取消")
      let data = imagePreviewOf(path, file,
                                hash = optStr(node, "hash"),
                                staged = optBool(node, "staged"),
                                untracked = optBool(node, "untracked"),
                                baseRev = optStr(node, "base"),
                                headRev = optStr(node, "head"))
      result = limited(okEnvelope(data), "图片预览")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc reflogWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    try:
      let node = payload(args)
      let path = requirePath(node)
      let bad = readRepo(path)
      if bad.len > 0:
        return bad
      let limit = optInt(node, "limit", 80)
      if context.isCancelled:
        return errEnvelope("timeout", "已取消")
      let entries = reflogOf(path, limit)
      var arr = newJArray()
      for e in entries:
        arr.add %*{
          "hash": e.hash,
          "shortHash": e.shortHash,
          "selector": e.selector,
          "action": e.action,
          "epochMs": e.epochMs,
        }
      result = limited(okEnvelope(%*{"entries": arr}), "reflog")
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc blameWork(args: string, context: IpcCallContext): string =
  ## Docs/04 §3.5, docs/07 M5.3: segmented blame (<= 2000 lines per call, <= 240 KB).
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
      let hash = optStr(node, "hash")
      let minLine = max(1, optInt(node, "minLine", 1))
      let segLen = min(2000, max(100, optInt(node, "limit", 2000)))
      let maxLine = minLine + segLen - 1
      if context.isCancelled:
        return errEnvelope("timeout", "已取消")
      let started = getMonoTime()
      let allLines = blameOf(path, file, hash, minLine, maxLine + 1)
      var hasMore = false
      var lines = allLines
      if lines.len > segLen:
        hasMore = true
        lines.setLen(segLen)
      # Enforce 240 KB IPC cap even if lines are very long.
      var arr = newJArray()
      var bytes = 256
      for bl in lines:
        let item = toJson(bl)
        let s = $item
        if bytes + s.len > 235_000 and arr.len > 0:
          hasMore = true
          break
        arr.add item
        bytes += s.len + 1
      let lastLine = if arr.len > 0: arr[^1]{"line"}.getInt(minLine) else: minLine
      result = okEnvelope(%*{
        "lines": arr,
        "minLine": minLine,
        "nextLine": lastLine + 1,
        "hasMore": hasMore,
        "ms": (getMonoTime() - started).inMilliseconds,
      })
    except CatchableError as e:
      result = errEnvelope("internal", e.msg)

proc registerLogDiffServices*() =
  try:
    cleanOldBlobs()
  except OSError:
    discard # A cache maintenance failure must not prevent startup.
  bindBackgroundService("Log", [
    backgroundMethod("list", logWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("files", filesWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("fileStats", fileStatsWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("refs", refsWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 10_000),
    backgroundMethod("compareFiles", compareFilesWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("reflog", reflogWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 15_000),
  ])
  bindBackgroundService("Diff", [
    backgroundMethod("commit", diffWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("workdir", diffWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("context", diffWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("chunk", chunkWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("range", diffRangeWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
    backgroundMethod("image", diffImageWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 20_000),
  ])
  bindBackgroundService("Blame", [
    backgroundMethod("file", blameWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 30_000),
  ])
