## In-process Git object database reader (loose objects + pack v2 indexes).
##
## Supports the read-only paths Knit needs for history and commit diffs:
## commits, trees, blobs and annotated tags. Any unsupported format, missing
## object, alternates-only object or corrupt entry returns `ok = false` so the
## caller can transparently fall back to the Git CLI. Pack indexes are cached
## (immutable once written, validated by mtime/size) while decoded objects are
## cached per operation.

import std/[algorithm, locks, memfiles, os, strutils, tables, times]

import ../types
import ./inflate
import ./zlibc

type
  GitObjKind* = enum
    gokNone, gokCommit, gokTree, gokBlob, gokTag

  GitObject* = object
    kind*: GitObjKind
    data*: string

  PackIdx* = ref object
    idxPath*: string
    packPath*: string
    count*: int
    fanout*: array[256, uint32]
    data*: string            ## raw .idx contents (v2)
    hashesStart*: int
    offStart*: int
    largeStart*: int
    stampMtime*: int64
    stampSize*: int64

  RepoStore* = ref object
    workTree*: string
    gitDir*: string
    commonDir*: string
    objectsDir*: string
    packs*: seq[PackIdx]
    mapped*: seq[MemFile]
    hasMap*: seq[bool]

  ObjectCache* = ref object
    byOid*: Table[string, GitObject]
    byPos*: Table[string, GitObject]
    bytes*: int

const
  MaxCacheBytes = 48 * 1024 * 1024
  MaxDeltaDepth = 200

# --- small helpers ---------------------------------------------------------

proc isHexOid*(s: string): bool =
  if s.len != 40:
    return false
  for c in s:
    if c notin {'0'..'9', 'a'..'f', 'A'..'F'}:
      return false
  true

proc normalizeOid*(s: string): string =
  result = newString(s.len)
  for i, c in s:
    if c in {'A'..'F'}:
      result[i] = char(ord(c) + 32)
    else:
      result[i] = c

proc hexNibble(c: char): int {.inline.} =
  if c >= '0' and c <= '9': ord(c) - ord('0')
  elif c >= 'a' and c <= 'f': ord(c) - ord('a') + 10
  elif c >= 'A' and c <= 'F': ord(c) - ord('A') + 10
  else: 0

proc hexToRaw(oid: string): string =
  result = newString(20)
  for i in 0 ..< 20:
    let hi = hexNibble(oid[i * 2])
    let lo = hexNibble(oid[i * 2 + 1])
    result[i] = char((hi shl 4) or lo)

proc rawToHex(raw: openArray[char]): string =
  const digits = "0123456789abcdef"
  result = newString(raw.len * 2)
  for i in 0 ..< raw.len:
    let b = ord(raw[i])
    result[i * 2] = digits[(b shr 4) and 0x0f]
    result[i * 2 + 1] = digits[b and 0x0f]

proc rawToHexStr(raw: string): string =
  const digits = "0123456789abcdef"
  result = newString(raw.len * 2)
  for i in 0 ..< raw.len:
    let b = ord(raw[i])
    result[i * 2] = digits[(b shr 4) and 0x0f]
    result[i * 2 + 1] = digits[b and 0x0f]

proc u32be(data: string, pos: int): uint32 {.inline.} =
  uint32(ord(data[pos])) shl 24 or uint32(ord(data[pos + 1])) shl 16 or
    uint32(ord(data[pos + 2])) shl 8 or uint32(ord(data[pos + 3]))

proc u64be(data: string, pos: int): uint64 {.inline.} =
  (uint64(u32be(data, pos)) shl 32) or uint64(u32be(data, pos + 4))

proc newObjectCache*(): ObjectCache =
  ObjectCache(byOid: initTable[string, GitObject](),
              byPos: initTable[string, GitObject]())

# --- global object cache ---------------------------------------------------
# Git objects are content-addressed, so decoded data can be cached process-wide
# without invalidation. Budget is bounded; entries are immutable and copied out
# under the lock.

const GlobalCacheBudget = 64 * 1024 * 1024

var
  globalCacheLock: Lock
  globalObjByOid: Table[string, GitObject]
  globalObjByPos: Table[string, GitObject]
  globalObjBytes = 0
initLock(globalCacheLock)

proc globalGetOid(oid: string, obj: var GitObject): bool =
  acquire(globalCacheLock)
  if globalObjByOid.hasKey(oid):
    obj = globalObjByOid[oid]
    result = true
  release(globalCacheLock)

proc globalGetPos(key: string, obj: var GitObject): bool =
  acquire(globalCacheLock)
  if globalObjByPos.hasKey(key):
    obj = globalObjByPos[key]
    result = true
  release(globalCacheLock)

proc globalPutOid(oid: string, obj: GitObject) =
  if obj.data.len > GlobalCacheBudget div 4:
    return
  acquire(globalCacheLock)
  let delta = if globalObjByOid.hasKey(oid):
                obj.data.len - globalObjByOid[oid].data.len
              else:
                obj.data.len
  if globalObjBytes + max(delta, 0) > GlobalCacheBudget:
    globalObjByOid.clear()
    globalObjByPos.clear()
    globalObjBytes = 0
    if obj.data.len > GlobalCacheBudget:
      release(globalCacheLock)
      return
    globalObjByOid[oid] = obj
    globalObjBytes += obj.data.len
  else:
    globalObjBytes += delta
    globalObjByOid[oid] = obj
  release(globalCacheLock)

proc globalPutPos(key: string, obj: GitObject) =
  if obj.data.len > GlobalCacheBudget div 4:
    return
  acquire(globalCacheLock)
  let delta = if globalObjByPos.hasKey(key):
                obj.data.len - globalObjByPos[key].data.len
              else:
                obj.data.len
  if globalObjBytes + max(delta, 0) > GlobalCacheBudget:
    globalObjByOid.clear()
    globalObjByPos.clear()
    globalObjBytes = 0
    if obj.data.len > GlobalCacheBudget:
      release(globalCacheLock)
      return
    globalObjByPos[key] = obj
    globalObjBytes += obj.data.len
  else:
    globalObjBytes += delta
    globalObjByPos[key] = obj
  release(globalCacheLock)

proc cachePutOid(cache: ObjectCache, oid: string, obj: GitObject) =
  globalPutOid(oid, obj)
  if cache == nil or obj.data.len > MaxCacheBytes:
    return
  if cache.bytes + obj.data.len > MaxCacheBytes and cache.byOid.len > 0:
    return
  cache.byOid[oid] = obj
  cache.bytes += obj.data.len

proc cachePutPos(cache: ObjectCache, key: string, obj: GitObject) =
  globalPutPos(key, obj)
  if cache == nil or obj.data.len > MaxCacheBytes:
    return
  if cache.bytes + obj.data.len > MaxCacheBytes and cache.byPos.len > 0:
    return
  cache.byPos[key] = obj
  cache.bytes += obj.data.len

# --- pack index cache ------------------------------------------------------

var
  packCacheLock: Lock
  packCache: Table[string, PackIdx]
initLock(packCacheLock)

proc parsePackIdx(idxPath, packPath: string): PackIdx =
  var data: string
  try:
    data = readFile(idxPath)
  except CatchableError:
    return nil
  if data.len < 8 + 1024 + 40:
    return nil
  if data[0] != '\xff' or data[1] != 't' or data[2] != 'O' or data[3] != 'c':
    return nil # pack index v1 is intentionally unsupported -> CLI fallback
  let version = u32be(data, 4)
  if version != 2:
    return nil
  let count = int(u32be(data, 8 + 255 * 4))
  let hashesStart = 8 + 1024
  let crcStart = hashesStart + count * 20
  let offStart = crcStart + count * 4
  let largeStart = offStart + count * 4
  if count < 0 or offStart + count * 4 > data.len:
    return nil
  result = PackIdx(idxPath: idxPath, packPath: packPath, count: count,
                   data: data, hashesStart: hashesStart, offStart: offStart,
                   largeStart: largeStart)
  for i in 0 ..< 256:
    result.fanout[i] = u32be(data, 8 + i * 4)

proc fileStamp(path: string): tuple[mtime: int64, size: int64, ok: bool] =
  try:
    let t = getLastModificationTime(path)
    let sz = getFileSize(path)
    (t.toUnix * 1_000_000_000'i64 + t.nanosecond.int64, sz.int64, true)
  except CatchableError:
    (0'i64, 0'i64, false)

proc getPackIdx(idxPath, packPath: string): PackIdx =
  let stamp = fileStamp(idxPath)
  if not stamp.ok:
    return nil
  let key = idxPath
  acquire(packCacheLock)
  if packCache.hasKey(key):
    let cached = packCache[key]
    if cached.stampMtime == stamp.mtime and cached.stampSize == stamp.size:
      release(packCacheLock)
      return cached
  release(packCacheLock)
  result = parsePackIdx(idxPath, packPath)
  if result == nil:
    return nil
  result.stampMtime = stamp.mtime
  result.stampSize = stamp.size
  acquire(packCacheLock)
  if packCache.len > 256:
    packCache.clear()
  packCache[key] = result
  release(packCacheLock)

proc findInPack(pack: PackIdx, rawOid: string): int =
  ## Returns the object offset+1, or 0 when absent (offset 0 is invalid).
  if pack == nil or rawOid.len != 20:
    return 0
  let first = ord(rawOid[0])
  var lo = if first == 0: 0 else: int(pack.fanout[first - 1])
  var hi = int(pack.fanout[first])
  if hi > pack.count: hi = pack.count
  let data = pack.data
  while lo < hi:
    let mid = (lo + hi) shr 1
    let base = pack.hashesStart + mid * 20
    var cmp = 0
    for i in 0 ..< 20:
      let a = ord(rawOid[i])
      let b = ord(data[base + i])
      if a != b:
        cmp = if a < b: -1 else: 1
        break
    if cmp == 0:
      let offPos = pack.offStart + mid * 4
      let raw = u32be(data, offPos)
      var off: uint64
      if (raw and 0x80000000'u32) != 0:
        let idx = int(raw and 0x7fffffff'u32)
        let lp = pack.largeStart + idx * 8
        if lp + 8 > data.len:
          return 0
        off = u64be(data, lp)
      else:
        off = uint64(raw)
      if off == 0 or off > uint64(high(int) - 1):
        return 0
      return int(off) + 1
    elif cmp < 0:
      hi = mid
    else:
      lo = mid + 1
  0

proc findInPackOid(pack: PackIdx, rawOid: string): tuple[found: bool, offset: uint64] =
  let enc = findInPack(pack, rawOid)
  if enc == 0:
    (false, 0'u64)
  else:
    (true, uint64(enc - 1))

# --- loose objects ---------------------------------------------------------

proc parseLooseObject(compressed: string): tuple[ok: bool, obj: GitObject] =
  var raw: string
  let fast = inflateFromStringFast(compressed)
  if fast.ok:
    raw = fast.data
  else:
    try:
      raw = inflateZlibString(compressed)
    except CatchableError:
      return (false, GitObject())
  let nul = raw.find('\0')
  if nul <= 0:
    return (false, GitObject())
  let header = raw[0 ..< nul]
  let sp = header.find(' ')
  if sp <= 0:
    return (false, GitObject())
  let kindStr = header[0 ..< sp]
  var size = 0
  try:
    size = parseInt(header[sp + 1 .. ^1])
  except ValueError:
    return (false, GitObject())
  let body = raw[nul + 1 .. ^1]
  if size != body.len:
    return (false, GitObject())
  let kind =
    case kindStr
    of "commit": gokCommit
    of "tree": gokTree
    of "blob": gokBlob
    of "tag": gokTag
    else: gokNone
  if kind == gokNone:
    return (false, GitObject())
  (true, GitObject(kind: kind, data: body))

# --- pack objects ----------------------------------------------------------

proc applyDelta(base, delta: string): tuple[ok: bool, data: string] =
  var pos = 0
  proc readVarint(): uint64 =
    var shift = 0'u64
    var val = 0'u64
    while pos < delta.len:
      let b = ord(delta[pos])
      inc pos
      val = val or (uint64(b and 0x7f) shl shift)
      if (b and 0x80) == 0:
        break
      shift += 7'u64
      if shift > 63'u64:
        return high(uint64)
    val
  let baseSize = readVarint()
  let resultSize = readVarint()
  if baseSize != uint64(base.len) or resultSize > uint64(256 * 1024 * 1024):
    return (false, "")
  var outStr = newStringOfCap(int(resultSize))
  var lastPos = -1
  while pos < delta.len:
    if pos <= lastPos:
      return (false, "")
    lastPos = pos
    let cmd = ord(delta[pos])
    inc pos
    if (cmd and 0x80) != 0:
      var copyOff = 0'u64
      var copySize = 0'u64
      if (cmd and 0x01) != 0 and pos < delta.len:
        copyOff = copyOff or uint64(ord(delta[pos])); inc pos
      if (cmd and 0x02) != 0 and pos < delta.len:
        copyOff = copyOff or (uint64(ord(delta[pos])) shl 8); inc pos
      if (cmd and 0x04) != 0 and pos < delta.len:
        copyOff = copyOff or (uint64(ord(delta[pos])) shl 16); inc pos
      if (cmd and 0x08) != 0 and pos < delta.len:
        copyOff = copyOff or (uint64(ord(delta[pos])) shl 24); inc pos
      if (cmd and 0x10) != 0 and pos < delta.len:
        copySize = copySize or uint64(ord(delta[pos])); inc pos
      if (cmd and 0x20) != 0 and pos < delta.len:
        copySize = copySize or (uint64(ord(delta[pos])) shl 8); inc pos
      if (cmd and 0x40) != 0 and pos < delta.len:
        copySize = copySize or (uint64(ord(delta[pos])) shl 16); inc pos
      if copySize == 0:
        copySize = 0x10000'u64
      if copyOff + copySize > uint64(base.len) or outStr.len + int(copySize) > int(resultSize):
        return (false, "")
      let oldLen = outStr.len
      outStr.setLen(oldLen + int(copySize))
      if copySize > 0:
        copyMem(addr outStr[oldLen], unsafeAddr base[int(copyOff)], int(copySize))
    elif cmd != 0:
      if pos + cmd > delta.len or outStr.len + cmd > int(resultSize):
        return (false, "")
      let oldLen = outStr.len
      outStr.setLen(oldLen + cmd)
      copyMem(addr outStr[oldLen], unsafeAddr delta[pos], cmd)
      pos += cmd
    else:
      return (false, "")
  if outStr.len != int(resultSize):
    return (false, "")
  (true, outStr)

type
  PackCursor = object
    mem: ptr UncheckedArray[byte]
    memLen: int
    pos: int

proc nextByte(c: var PackCursor): int {.inline.} =
  if c.pos >= c.memLen:
    return -1
  result = int(c.mem[c.pos])
  inc c.pos

proc readBytes(c: var PackCursor, count: int): string =
  if count <= 0:
    return ""
  if count > c.memLen - c.pos:
    return ""
  result = newString(count)
  copyMem(addr result[0], addr c.mem[c.pos], count)
  c.pos += count

proc readObjectWith(store: RepoStore, oidHex: string, cache: ObjectCache,
                    depth: int): tuple[ok: bool, obj: GitObject]

proc readPackEntry(store: RepoStore, pack: PackIdx, offset: uint64,
                   cache: ObjectCache, mem: ptr UncheckedArray[byte],
                   memLen: int, depth: int,
                   oidHex = ""): tuple[ok: bool, obj: GitObject] =
  if depth > MaxDeltaDepth or mem == nil:
    return (false, GitObject())
  let posKey = pack.packPath & ":" & $offset
  var cached: GitObject
  if globalGetPos(posKey, cached):
    if oidHex.len > 0:
      cachePutOid(cache, oidHex, cached)
    return (true, cached)
  if cache != nil and cache.byPos.hasKey(posKey):
    cached = cache.byPos[posKey]
    if oidHex.len > 0:
      cachePutOid(cache, oidHex, cached)
    return (true, cached)
  if offset >= uint64(memLen):
    return (false, GitObject())
  var cur = PackCursor(mem: mem, memLen: memLen, pos: int(offset))
  let c0 = cur.nextByte()
  if c0 < 0:
    return (false, GitObject())
  let objType = (c0 shr 4) and 0x07
  var size = int64(c0 and 0x0f)
  var shift = 4
  var c = c0
  while (c and 0x80) != 0:
    c = cur.nextByte()
    if c < 0:
      return (false, GitObject())
    if shift <= 56:
      size = size or (int64(c and 0x7f) shl shift)
    shift += 7
    if shift > 63:
      return (false, GitObject())
  if size < 0 or size > 512 * 1024 * 1024:
    return (false, GitObject())

  var deltaBasePos = 0'u64
  var deltaBaseOid = ""
  if objType == 6:
    # OFS_DELTA: negative offset encoded big-endian with +1 bias.
    c = cur.nextByte()
    if c < 0:
      return (false, GitObject())
    var ofs = uint64(c and 0x7f)
    while (c and 0x80) != 0:
      c = cur.nextByte()
      if c < 0:
        return (false, GitObject())
      if ofs > (high(uint64) shr 8):
        return (false, GitObject())
      ofs = ((ofs + 1) shl 7) or uint64(c and 0x7f)
    if ofs == 0 or ofs > offset:
      return (false, GitObject())
    deltaBasePos = offset - ofs
  elif objType == 7:
    # REF_DELTA: 20-byte base object id.
    let rawBase = cur.readBytes(20)
    if rawBase.len != 20:
      return (false, GitObject())
    deltaBaseOid = rawToHexStr(rawBase)
  elif objType notin {1, 2, 3, 4}:
    return (false, GitObject())

  if cur.pos >= memLen:
    return (false, GitObject())
  let srcPtr = cast[ptr UncheckedArray[byte]](addr mem[cur.pos])
  let avail = memLen - cur.pos
  var inflated: string
  let fast = inflateFromMemFast(srcPtr, avail, int(size))
  if fast.ok:
    inflated = fast.data
  else:
    try:
      inflated = inflateZlibMem(srcPtr, avail)
    except CatchableError:
      return (false, GitObject())
  if int64(inflated.len) != size:
    return (false, GitObject())

  var obj: GitObject
  if objType == 6:
    let baseKey = pack.packPath & ":" & $deltaBasePos
    var base: GitObject
    if cache != nil and cache.byPos.hasKey(baseKey):
      base = cache.byPos[baseKey]
    else:
      let baseRes = readPackEntry(store, pack, deltaBasePos, cache, mem,
                                  memLen, depth + 1)
      if not baseRes.ok:
        return (false, GitObject())
      base = baseRes.obj
    let applied = applyDelta(base.data, inflated)
    if not applied.ok:
      return (false, GitObject())
    obj = GitObject(kind: base.kind, data: applied.data)
  elif objType == 7:
    var base: GitObject
    var haveBase = false
    if cache != nil and cache.byOid.hasKey(deltaBaseOid):
      base = cache.byOid[deltaBaseOid]
      haveBase = true
    if not haveBase:
      # Try the same pack first, then any object source.
      let rawBase = hexToRaw(deltaBaseOid)
      let found = findInPackOid(pack, rawBase)
      if found.found:
        let baseRes = readPackEntry(store, pack, found.offset, cache, mem,
                                    memLen, depth + 1, deltaBaseOid)
        if baseRes.ok:
          base = baseRes.obj
          haveBase = true
      if not haveBase:
        let baseRes = readObjectWith(store, deltaBaseOid, cache, depth + 1)
        if not baseRes.ok:
          return (false, GitObject())
        base = baseRes.obj
    let applied = applyDelta(base.data, inflated)
    if not applied.ok:
      return (false, GitObject())
    obj = GitObject(kind: base.kind, data: applied.data)
  else:
    let kind =
      case objType
      of 1: gokCommit
      of 2: gokTree
      of 3: gokBlob
      of 4: gokTag
      else: gokNone
    obj = GitObject(kind: kind, data: inflated)

  cachePutPos(cache, posKey, obj)
  if oidHex.len > 0:
    cachePutOid(cache, oidHex, obj)
  (true, obj)

proc readObjectWith(store: RepoStore, oidHex: string, cache: ObjectCache,
                    depth: int): tuple[ok: bool, obj: GitObject] =
  if store == nil or depth > MaxDeltaDepth:
    return (false, GitObject())
  let oid = normalizeOid(oidHex)
  if not isHexOid(oid):
    return (false, GitObject())
  if cache != nil and cache.byOid.hasKey(oid):
    return (true, cache.byOid[oid])
  var globalHit: GitObject
  if globalGetOid(oid, globalHit):
    if cache != nil:
      cache.byOid[oid] = globalHit
    return (true, globalHit)

  # Packs first: packed repositories avoid a stat on the loose path for every
  # read. Newly committed objects that are not packed yet still hit loose.
  let rawOid = hexToRaw(oid)
  for pi in 0 ..< store.packs.len:
    let pack = store.packs[pi]
    let found = findInPackOid(pack, rawOid)
    if not found.found:
      continue
    if pi >= store.hasMap.len or not store.hasMap[pi] or store.mapped[pi].mem == nil:
      return (false, GitObject())
    let mem = cast[ptr UncheckedArray[byte]](store.mapped[pi].mem)
    return readPackEntry(store, pack, found.offset, cache, mem,
                         store.mapped[pi].size, depth, oid)

  # Loose object fallback.
  let loosePath = store.objectsDir / oid[0 .. 1] / oid[2 .. 39]
  if fileExists(loosePath):
    try:
      let compressed = readFile(loosePath)
      let parsed = parseLooseObject(compressed)
      if parsed.ok:
        cachePutOid(cache, oid, parsed.obj)
        return (true, parsed.obj)
    except CatchableError:
      discard
  (false, GitObject())

proc readObject*(store: RepoStore, oidHex: string,
                 cache: ObjectCache = nil): tuple[ok: bool, obj: GitObject] =
  readObjectWith(store, oidHex, cache, 0)

proc readObjectBytes*(store: RepoStore, oidHex: string,
                      cache: ObjectCache = nil): tuple[ok: bool, data: string] =
  let res = readObjectWith(store, oidHex, cache, 0)
  if not res.ok:
    return (false, "")
  (true, res.obj.data)

# --- repository discovery --------------------------------------------------

proc normalizeAbs(path: string): string =
  types.normalizePath(path)

proc resolveGitDir(repoPath: string): string =
  let dotGit = repoPath / ".git"
  if dirExists(dotGit):
    return normalizeAbs(dotGit)
  if fileExists(dotGit):
    try:
      let text = readFile(dotGit).strip()
      if text.startsWith("gitdir:"):
        let rawTarget = text["gitdir:".len .. ^1].strip()
        let resolved =
          if rawTarget.isAbsolute: rawTarget
          else: repoPath / rawTarget
        if dirExists(resolved):
          return normalizeAbs(resolved)
    except CatchableError:
      discard
  # Bare repository passed directly.
  if dirExists(repoPath / "objects") and fileExists(repoPath / "HEAD"):
    return normalizeAbs(repoPath)
  ""

proc openStore*(repoPath: string): RepoStore =
  if repoPath.len == 0:
    return nil
  let gitDir = resolveGitDir(repoPath)
  if gitDir.len == 0:
    return nil
  var commonDir = gitDir
  let commonFile = gitDir / "commondir"
  if fileExists(commonFile):
    try:
      let raw = readFile(commonFile).strip()
      if raw.len > 0:
        let resolved = if raw.isAbsolute: raw else: gitDir / raw
        if dirExists(resolved):
          commonDir = normalizeAbs(resolved)
    except CatchableError:
      discard
  let objectsDir = commonDir / "objects"
  if not dirExists(objectsDir):
    return nil
  result = RepoStore(
    workTree: types.normalizePath(repoPath),
    gitDir: gitDir,
    commonDir: commonDir,
    objectsDir: objectsDir,
  )
  let packDir = objectsDir / "pack"
  if dirExists(packDir):
    try:
      for kind, path in walkDir(packDir, relative = false, checkDir = false):
        if kind == pcFile and path.endsWith(".idx"):
          let packPath = path[0 ..< path.len - 4] & ".pack"
          if fileExists(packPath):
            let idx = getPackIdx(path, packPath)
            if idx != nil:
              result.packs.add idx
    except OSError:
      discard
  # Map packs once per store; reads then become pointer slices + inflate with
  # no per-object open/seek/read syscalls.
  result.mapped = newSeq[MemFile](result.packs.len)
  result.hasMap = newSeq[bool](result.packs.len)
  for pi, pack in result.packs:
    try:
      result.mapped[pi] = memfiles.open(pack.packPath, fmRead)
      result.hasMap[pi] = result.mapped[pi].mem != nil
    except CatchableError:
      result.hasMap[pi] = false
  # If pack indexes are unreadable (e.g. v1), callers fall back via lookup
  # failure; loose objects still work.

proc closeStore*(store: RepoStore) =
  ## Release memory-mapped pack views. Safe to call more than once.
  if store == nil:
    return
  for i in 0 ..< store.mapped.len:
    if i < store.hasMap.len and store.hasMap[i]:
      try:
        close(store.mapped[i])
      except CatchableError:
        discard
      store.hasMap[i] = false
  store.mapped.setLen(0)
  store.hasMap.setLen(0)

proc resolveRepoDirs(repoPath: string): tuple[ok: bool, gitDir, commonDir: string] =
  if repoPath.len == 0:
    return
  let gitDir = resolveGitDir(repoPath)
  if gitDir.len == 0:
    return
  var commonDir = gitDir
  let commonFile = gitDir / "commondir"
  if fileExists(commonFile):
    try:
      let raw = readFile(commonFile).strip()
      if raw.len > 0:
        let resolved = if raw.isAbsolute: raw else: gitDir / raw
        if dirExists(resolved):
          commonDir = normalizeAbs(resolved)
    except CatchableError:
      discard
  (true, gitDir, commonDir)

proc fpMix(h: var uint64, s: string) =
  const FnvPrime = 1099511628211'u64
  for c in s:
    h = (h xor uint64(ord(c))) * FnvPrime

proc fpMixFileStat(h: var uint64, path, label: string, ok: var bool) =
  ## Large immutable-until-replaced files (packed-refs): atomic replacement
  ## changes nanosecond mtime and/or size; avoids hashing the whole file on
  ## every Log.list cache validation.
  if not ok:
    return
  if not fileExists(path):
    fpMix(h, label & ":absent;")
    return
  let st = fileStamp(path)
  if not st.ok:
    ok = false
    return
  fpMix(h, label & ":" & $st.mtime & ":" & $st.size & ";")

proc fpMixFile(h: var uint64, path, label: string, ok: var bool) =
  if not ok:
    return
  if not fileExists(path):
    fpMix(h, label & ":absent;")
    return
  try:
    let content = readFile(path)
    fpMix(h, label)
    fpMix(h, ":")
    fpMix(h, content)
    fpMix(h, ";")
  except CatchableError:
    ok = false

proc fpMixDir(h: var uint64, dir, label: string, ok: var bool) =
  if not ok or not dirExists(dir):
    return
  try:
    var names: seq[string] = @[]
    for kind, path in walkDir(dir, relative = false, checkDir = true):
      names.add path
    names.sort()
    for path in names:
      let base = path.lastPathPart
      if base.endsWith(".lock"):
        continue
      if dirExists(path):
        fpMix(h, "D:")
        fpMixDir(h, path, label & "/" & base, ok)
      elif fileExists(path):
        fpMixFile(h, path, label & "/" & base, ok)
  except OSError:
    ok = false

proc repoStateFingerprint*(repoPath: string): tuple[ok: bool, fp: string] =
  ## Content fingerprint of HEAD + all refs (packed and loose). Used to
  ## validate response caches without trusting filesystem timestamp granularity.
  let dirs = resolveRepoDirs(repoPath)
  if not dirs.ok:
    return
  var h = 14695981039346656037'u64
  var ok = true
  fpMixFile(h, dirs.gitDir / "HEAD", "HEAD", ok)
  fpMixFileStat(h, dirs.commonDir / "packed-refs", "packed-refs", ok)
  fpMixDir(h, dirs.commonDir / "refs", "refs", ok)
  if types.pathKey(dirs.gitDir) != types.pathKey(dirs.commonDir):
    fpMixDir(h, dirs.gitDir / "refs", "worktree-refs", ok)
  fpMixDir(h, dirs.commonDir / "reftable", "reftable", ok)
  if not ok:
    return
  result.ok = true
  result.fp = $h

# --- commits and trees -----------------------------------------------------

type
  NativeCommit* = object
    hash*: string
    tree*: string
    parents*: seq[string]
    authorName*: string
    authorEmail*: string
    authorTime*: int64
    committerTime*: int64
    message*: string
    ok*: bool

  TreeEntry* = object
    mode*: uint32
    name*: string
    oid*: string   ## 40-char hex
    isTree*: bool

proc parseCommitObject*(oid, data: string): NativeCommit =
  result.hash = oid
  let sep = data.find("\n\n")
  let headerEnd = if sep >= 0: sep else: data.len
  let msgStart = if sep >= 0: sep + 2 else: data.len
  var pos = 0
  while pos < headerEnd:
    var nl = data.find('\n', pos)
    if nl < 0 or nl > headerEnd: nl = headerEnd
    let line = data[pos ..< nl]
    pos = nl + 1
    if line.startsWith("tree "):
      result.tree = normalizeOid(line["tree ".len .. ^1].strip())
    elif line.startsWith("parent "):
      result.parents.add normalizeOid(line["parent ".len .. ^1].strip())
    elif line.startsWith("author "):
      let rest = line["author ".len .. ^1]
      let lt = rest.rfind('<')
      let gt = rest.find('>', max(lt, 0))
      if lt >= 0 and gt > lt:
        result.authorName = rest[0 ..< lt].strip()
        result.authorEmail = rest[lt + 1 ..< gt].strip()
        let tail = rest[gt + 1 .. ^1].splitWhitespace()
        if tail.len >= 1:
          try: result.authorTime = parseInt(tail[0]).int64
          except ValueError: result.authorTime = 0
    elif line.startsWith("committer "):
      let rest = line["committer ".len .. ^1]
      let gt = rest.rfind('>')
      if gt >= 0:
        let tail = rest[gt + 1 .. ^1].splitWhitespace()
        if tail.len >= 1:
          try: result.committerTime = parseInt(tail[0]).int64
          except ValueError: result.committerTime = 0
  result.message = if msgStart < data.len: data[msgStart .. ^1] else: ""
  result.ok = result.tree.len == 40
  if result.committerTime == 0:
    result.committerTime = result.authorTime

var
  commitCacheLock: Lock
  commitCache: Table[string, NativeCommit]
initLock(commitCacheLock)

proc readCommit*(store: RepoStore, oidHex: string,
                 cache: ObjectCache): NativeCommit =
  let oid = normalizeOid(oidHex)
  acquire(commitCacheLock)
  if commitCache.hasKey(oid):
    result = commitCache[oid]
    release(commitCacheLock)
    return
  release(commitCacheLock)
  let res = readObjectWith(store, oid, cache, 0)
  if not res.ok or res.obj.kind != gokCommit:
    return NativeCommit(ok: false)
  result = parseCommitObject(oid, res.obj.data)
  if result.ok:
    acquire(commitCacheLock)
    if commitCache.len > 24_000:
      commitCache.clear()
    commitCache[oid] = result
    release(commitCacheLock)

proc parseTreeObject*(data: string): seq[TreeEntry] =
  var pos = 0
  while pos < data.len:
    let sp = data.find(' ', pos)
    if sp <= pos:
      break
    var mode = 0'u32
    var modeOk = true
    for i in pos ..< sp:
      let c = data[i]
      if c < '0' or c > '7':
        modeOk = false
        break
      mode = (mode shl 3) or uint32(ord(c) - ord('0'))
    if not modeOk:
      break
    let nul = data.find('\0', sp + 1)
    if nul < 0 or nul + 21 > data.len:
      break
    let name = data[sp + 1 ..< nul]
    var hex = newString(40)
    const digits = "0123456789abcdef"
    let oidStart = nul + 1
    for i in 0 ..< 20:
      let b = ord(data[oidStart + i])
      hex[i * 2] = digits[(b shr 4) and 0x0f]
      hex[i * 2 + 1] = digits[b and 0x0f]
    var entry = TreeEntry(
      mode: mode,
      name: name,
      oid: hex,
    )
    # Git file type bits: 040000 tree, 160000 gitlink.
    let typ = mode and 0o170000'u32
    entry.isTree = typ == 0o040000'u32
    result.add entry
    pos = nul + 21

proc readTree*(store: RepoStore, oidHex: string,
               cache: ObjectCache): seq[TreeEntry] =
  let res = readObjectWith(store, oidHex, cache, 0)
  if not res.ok or res.obj.kind != gokTree:
    return @[]
  parseTreeObject(res.obj.data)

proc treeEntryMap(entries: seq[TreeEntry]): Table[string, TreeEntry] =
  result = initTable[string, TreeEntry]()
  for e in entries:
    result[e.name] = e

proc lookupTreePath*(store: RepoStore, rootTreeOid, path: string,
                     cache: ObjectCache): tuple[found: bool, entry: TreeEntry] =
  var cur = rootTreeOid
  let clean = path.strip(chars = {'/'})
  if clean.len == 0 or cur.len != 40:
    return (false, TreeEntry())
  let parts = clean.split('/')
  for idx, part in parts:
    if part.len == 0:
      return (false, TreeEntry())
    let entries = readTree(store, cur, cache)
    if entries.len == 0:
      return (false, TreeEntry())
    var found = false
    var hit: TreeEntry
    for e in entries:
      if e.name == part:
        found = true
        hit = e
        break
    if not found:
      return (false, TreeEntry())
    if idx == parts.high:
      return (true, hit)
    if not hit.isTree:
      return (false, TreeEntry())
    cur = hit.oid
  (false, TreeEntry())

# --- refs ------------------------------------------------------------------

type
  NativeRef* = object
    fullName*: string
    oid*: string        ## resolved target; for tags peeled commit when possible
    rawOid*: string
    isSymbolic*: bool

proc readFileTrim(path: string): string =
  try:
    readFile(path).strip()
  except CatchableError:
    ""

proc readHeadTarget*(store: RepoStore): tuple[kind: string, value: string] =
  ## kind = "symref" | "oid" | "unborn" | "none"
  let head = readFileTrim(store.gitDir / "HEAD")
  if head.len == 0:
    return ("none", "")
  if head.startsWith("ref:"):
    let target = head["ref:".len .. ^1].strip()
    return ("symref", target)
  if isHexOid(head):
    return ("oid", normalizeOid(head))
  ("none", "")

proc scanLooseRefs(store: RepoStore, dir: string, prefix: string,
                   outList: var seq[tuple[name, val: string]]) =
  if not dirExists(dir):
    return
  try:
    for kind, path in walkDir(dir, relative = false, checkDir = true):
      if kind == pcDir:
        scanLooseRefs(store, path, prefix & path.lastPathPart & "/", outList)
      elif kind == pcFile:
        let name = path.lastPathPart
        if name.endsWith(".lock"):
          continue
        let content = readFileTrim(path)
        if content.len > 0:
          outList.add (prefix & name, content)
  except OSError:
    discard

proc peelTagToCommit(store: RepoStore, oid: string, cache: ObjectCache,
                     depth = 0): string =
  if depth > 8 or not isHexOid(oid):
    return ""
  let res = readObjectWith(store, oid, cache, 0)
  if not res.ok:
    return ""
  if res.obj.kind == gokCommit:
    return normalizeOid(oid)
  if res.obj.kind != gokTag:
    return ""
  # Tag object: "object <oid>\ntype commit|tag|...\n..."
  for line in res.obj.data.splitLines():
    if line.len == 0:
      break
    if line.startsWith("object "):
      let target = normalizeOid(line["object ".len .. ^1].strip())
      return peelTagToCommit(store, target, cache, depth + 1)
  ""

proc collectAllRefs*(store: RepoStore, cache: ObjectCache): tuple[ok: bool, refs: seq[NativeRef]] =
  ## Load packed + loose refs once, sorted by full refname. Tags carry their
  ## peeled commit in `oid` (from packed-refs `^` lines or by reading tag
  ## objects only when needed). Loose refs override packed entries.
  var packed: seq[NativeRef] = @[]
  let path = store.commonDir / "packed-refs"
  var headerPeeled = false
  if fileExists(path):
    try:
      let text = readFile(path)
      var lastIdx = -1
      var sorted = true
      var prevName = ""
      var pos = 0
      while pos < text.len:
        var nl = text.find('\n', pos)
        var lineEnd = nl
        var nextPos = nl + 1
        if nl < 0:
          lineEnd = text.len
          nextPos = text.len
        let lineLen = lineEnd - pos
        if lineLen > 0:
          let c0 = text[pos]
          if c0 == '#':
            if lineLen > 16 and text[pos ..< min(lineEnd, pos + 64)].contains("peeled") and
                text[pos ..< min(lineEnd, pos + 16)].startsWith("# pack-refs with"):
              headerPeeled = true
          elif c0 == '^':
            if lastIdx >= 0:
              var p = text[pos + 1 ..< lineEnd].strip()
              if p.len == 40:
                p = normalizeOid(p)
                if isHexOid(p):
                  packed[lastIdx].oid = p
          elif lineLen >= 42 and text[pos + 40] == ' ':
            let oid = normalizeOid(text[pos ..< pos + 40])
            var nameStart = pos + 41
            var nameEnd = lineEnd
            while nameStart < nameEnd and text[nameStart] in {' ', '\t', '\r'}:
              inc nameStart
            while nameEnd > nameStart and text[nameEnd - 1] in {' ', '\t', '\r'}:
              dec nameEnd
            let name = text[nameStart ..< nameEnd]
            if isHexOid(oid) and name.len > 0 and name.startsWith("refs/"):
              if prevName.len > 0 and cmp(prevName, name) > 0:
                sorted = false
              prevName = name
              var e = NativeRef(fullName: name, rawOid: oid, oid: oid)
              if name.startsWith("refs/tags/") and not headerPeeled:
                # May be followed by a `^` peeled line; else we read the object once.
                e.oid = ""
              packed.add e
              lastIdx = packed.high
        if nl < 0:
          break
        pos = nextPos
      if not sorted:
        packed.sort(proc(a, b: NativeRef): int = cmp(a.fullName, b.fullName))
    except CatchableError:
      discard

  var loose: seq[tuple[name, val: string]] = @[]
  scanLooseRefs(store, store.commonDir / "refs", "refs/", loose)
  if types.pathKey(store.gitDir) != types.pathKey(store.commonDir):
    scanLooseRefs(store, store.gitDir / "refs", "refs/", loose)
  loose.sort(proc(a, b: tuple[name, val: string]): int = cmp(a[0], b[0]))

  # Merge sorted packed + sorted loose (loose wins on duplicate names).
  var merged: seq[NativeRef] = newSeqOfCap[NativeRef](packed.len + loose.len)
  var symTargets = initTable[string, string]()
  var i = 0
  var j = 0
  while i < packed.len or j < loose.len:
    if j < loose.len and (i >= packed.len or loose[j][0] <= packed[i].fullName):
      let name = loose[j][0]
      var val = loose[j][1]
      inc j
      while j < loose.len and loose[j][0] == name:
        val = loose[j][1]
        inc j
      if i < packed.len and packed[i].fullName == name:
        inc i
      if val.startsWith("ref:"):
        symTargets[name] = val["ref:".len .. ^1].strip()
        merged.add NativeRef(fullName: name, rawOid: "", oid: "", isSymbolic: true)
      else:
        let oid = normalizeOid(val)
        if not isHexOid(oid):
          continue
        var e = NativeRef(fullName: name, rawOid: oid, oid: oid)
        if name.startsWith("refs/tags/"):
          e.oid = "" # read tag object to distinguish lightweight/annotated
        merged.add e
    else:
      merged.add packed[i]
      inc i

  # Resolve symbolic refs (typically refs/remotes/*/HEAD).
  if symTargets.len > 0:
    var idxByName = initTable[string, int]()
    for k, rf in merged:
      idxByName[rf.fullName] = k
    proc resolveSym(name: string, depth: int): tuple[raw, target: string] =
      if depth > 8:
        return ("", "")
      if symTargets.hasKey(name):
        return resolveSym(symTargets[name], depth + 1)
      if idxByName.hasKey(name):
        let rf = merged[idxByName[name]]
        if rf.isSymbolic:
          return ("", "")
        return (rf.rawOid, rf.oid)
      ("", "")
    for rf in merged.mitems:
      if rf.isSymbolic and symTargets.hasKey(rf.fullName):
        let res = resolveSym(symTargets[rf.fullName], 0)
        if res.raw.len == 40:
          rf.rawOid = res.raw
          rf.oid = if res.target.len == 40: res.target else: res.raw

  # Resolve tags whose target isn't known from packed-refs.
  for rf in merged.mitems:
    if rf.isSymbolic or rf.oid.len == 40 or not rf.fullName.startsWith("refs/tags/"):
      continue
    let raw = rf.rawOid
    if not isHexOid(raw):
      continue
    let obj = readObjectWith(store, raw, cache, 0)
    if not obj.ok:
      continue
    if obj.obj.kind == gokCommit:
      rf.oid = raw
    elif obj.obj.kind == gokTag:
      let peeled = peelTagToCommit(store, raw, cache)
      if peeled.len == 40:
        rf.oid = peeled

  result.ok = true
  result.refs = merged

proc headInfo*(store: RepoStore, cache: ObjectCache): tuple[ok: bool, detached: bool,
    branch: string, oid: string] =
  ## Resolve HEAD without spawning git. `ok = false` when unborn/unsupported.
  let head = readHeadTarget(store)
  case head.kind
  of "symref":
    let allRefs = collectAllRefs(store, cache)
    for rf in allRefs.refs:
      if rf.fullName == head.value and rf.oid.len == 40:
        let branch =
          if head.value.startsWith("refs/heads/"): head.value["refs/heads/".len .. ^1]
          else: ""
        return (true, false, branch, rf.oid)
    (false, false, "", "")
  of "oid":
    (true, true, "", head.value)
  else:
    (false, false, "", "")

proc resolveCommitish*(store: RepoStore, rev: string, cache: ObjectCache,
                       isBranch: bool = true): tuple[ok: bool, oid: string] =
  let r = rev.strip()
  if r.len == 0 or r == "HEAD":
    let head = headInfo(store, cache)
    if head.ok and head.oid.len == 40:
      return (true, head.oid)
    return (false, "")
  if isHexOid(r):
    return (true, normalizeOid(r))
  if r.len == 40:
    return (false, "")
  var names: seq[string] = @[]
  if r.startsWith("refs/"):
    names.add r
  else:
    names.add "refs/heads/" & r
    names.add "refs/remotes/" & r
    names.add "refs/tags/" & r
  let allRefs = collectAllRefs(store, cache)
  for name in names:
    for rf in allRefs.refs:
      if rf.fullName == name:
        if rf.oid.len == 40:
          return (true, rf.oid)
        if name.startsWith("refs/tags/") and rf.rawOid.len == 40:
          let peeled = peelTagToCommit(store, rf.rawOid, cache)
          if peeled.len == 40:
            return (true, peeled)
        return (false, "")
  # Abbreviated object id (unique prefix) via pack/loose is rare; skip -> CLI.
  (false, "")

proc refEntriesForDecoration*(store: RepoStore, cache: ObjectCache): tuple[ok: bool,
    entries: seq[tuple[oid: string, display: string]]] =
  let refs = collectAllRefs(store, cache)
  if not refs.ok:
    return (false, @[])
  result.ok = true
  for rf in refs.refs:
    var name = rf.fullName
    if name.startsWith("refs/heads/"):
      name = name["refs/heads/".len .. ^1]
    elif name.startsWith("refs/remotes/"):
      name = name["refs/remotes/".len .. ^1]
    elif name.startsWith("refs/tags/"):
      name = "tag: " & name["refs/tags/".len .. ^1]
    result.entries.add (rf.oid, name)

proc refsOfNative*(store: RepoStore, cache: ObjectCache): tuple[ok: bool,
    refs: seq[tuple[name, typ, target: string]]] =
  let refs = collectAllRefs(store, cache)
  if not refs.ok:
    return (false, @[])
  result.ok = true
  for rf in refs.refs:
    var typ = ""
    var display = rf.fullName
    if rf.fullName.startsWith("refs/heads/"):
      typ = "branch"
      display = rf.fullName["refs/heads/".len .. ^1]
    elif rf.fullName.startsWith("refs/remotes/"):
      typ = "remote"
      display = rf.fullName["refs/remotes/".len .. ^1]
    elif rf.fullName.startsWith("refs/tags/"):
      typ = "tag"
      display = rf.fullName["refs/tags/".len .. ^1]
    else:
      continue
    result.refs.add (display, typ, rf.rawOid)
