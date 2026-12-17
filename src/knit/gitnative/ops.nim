## High-level read operations backed by the in-process object store:
## log pages, commit file lists, commit/range single-file diffs, refs.
##
## Every proc returns `ok = false` when the repository uses a feature the
## native reader does not cover (pack index v1, alternates, similarity
## renames, submodules, pathological diffs, ...). Callers then use Git CLI.

import std/[algorithm, strutils, tables]

import ../types
import ./[diffengine, store]

type
  LogPageResult* = object
    ok*: bool
    commits*: seq[Commit]
    hasMore*: bool
    nextCursor*: string

  CommitFilesResult* = object
    ok*: bool
    files*: seq[FileEntry]

  DiffResultNative* = object
    ok*: bool
    diff*: DiffFile

  RefsResult* = object
    ok*: bool
    refs*: seq[tuple[name, typ, target: string]]

# --- commit message formatting --------------------------------------------

proc splitSubjectBody(raw: string): tuple[subject, body: string] =
  ## Mimics Git's `%s` / `%b`: lines of the first paragraph are joined with a
  ## space; the body is everything after the first blank line.
  # Fast path for the overwhelmingly common "subject\n\nbody" shape.
  if raw.len > 0:
    let sep = raw.find("\n\n")
    if sep > 0:
      let firstNl = raw.find('\n')
      if firstNl == sep:
        result.subject = raw[0 ..< sep].strip(leading = false, trailing = true,
            chars = {'\r', ' ', '\t'})
        var bodyStart = sep + 2
        while bodyStart < raw.len and raw[bodyStart] in {'\n', '\r'}:
          inc bodyStart
        result.body = raw[bodyStart .. ^1].strip()
        return
  var lines: seq[string]
  var start = 0
  while start <= raw.len:
    let nl = raw.find('\n', start)
    if nl < 0:
      lines.add raw[start .. ^1]
      break
    lines.add raw[start ..< nl]
    start = nl + 1
  var i = 0
  while i < lines.len and lines[i].strip().len == 0:
    inc i
  var subjParts: seq[string]
  while i < lines.len:
    let line = lines[i]
    if line.strip().len == 0:
      inc i
      break
    subjParts.add line.strip(leading = false, trailing = true, chars = {'\r'})
    inc i
  result.subject = subjParts.join(" ")
  var bodyLines: seq[string]
  while i < lines.len:
    bodyLines.add lines[i].strip(leading = false, trailing = true, chars = {'\r'})
    inc i
  result.body = bodyLines.join("\n").strip()

proc commitToWire(nc: NativeCommit): Commit =
  var c = Commit(
    hash: nc.hash,
    shortHash: if nc.hash.len >= 7: nc.hash[0 ..< 7] else: nc.hash,
    parents: nc.parents,
    authorName: sanitizeUtf8(nc.authorName),
    authorEmail: sanitizeUtf8(nc.authorEmail),
    committedAt: nc.authorTime * 1000,
  )
  let parts = splitSubjectBody(nc.message)
  c.subject = sanitizeUtf8(parts.subject)
  c.body = sanitizeUtf8(parts.body)
  if c.subject.len > 300:
    c.subject = truncateUtf8(c.subject, 300) & "…"
  if c.body.len > 600:
    c.body = truncateUtf8(c.body, 600) & "…"
  c

# --- log -------------------------------------------------------------------

type
  WalkItem = object
    commit: NativeCommit
    order: int

  CommitHeap = object
    items: seq[WalkItem]

proc higher(a, b: WalkItem): bool =
  ## Newer commits first; equal timestamps keep discovery order (FIFO).
  if a.commit.committerTime != b.commit.committerTime:
    a.commit.committerTime > b.commit.committerTime
  else:
    a.order < b.order

proc heapPush(h: var CommitHeap, item: WalkItem) =
  h.items.add item
  var i = h.items.high
  while i > 0:
    let parent = (i - 1) shr 1
    if higher(h.items[i], h.items[parent]):
      swap(h.items[i], h.items[parent])
      i = parent
    else:
      break

proc heapPop(h: var CommitHeap): WalkItem =
  result = h.items[0]
  let last = h.items.pop()
  if h.items.len > 0:
    h.items[0] = last
    var i = 0
    while true:
      let l = i * 2 + 1
      if l >= h.items.len:
        break
      let r = l + 1
      var best = l
      if r < h.items.len and higher(h.items[r], h.items[l]):
        best = r
      if higher(h.items[best], h.items[i]):
        swap(h.items[i], h.items[best])
        i = best
      else:
        break

proc rankRef(name: string): int =
  if name.startsWith("HEAD"): 0
  elif name.startsWith("tag:"): 2
  elif '/' in name: 1
  else: 3

proc refsSortCmp(a, b: string): int =
  cmp(rankRef(a), rankRef(b))

proc logPageNative*(repoPath: string, limit: int, branch = "",
                    allBranches = false, cursor = ""): LogPageResult =
  ## Native paginated log. Only normal/branch/all-branch queries; content
  ## search and path-follow stay on the CLI.
  let store = openStore(repoPath)
  if store == nil:
    return
  defer: closeStore(store)
  let cache = newObjectCache()
  let targetLimit = max(1, limit)

  # Read refs/HEAD once and reuse for starting points, decoration and HEAD.
  let allRefs = collectAllRefs(store, cache)
  if not allRefs.ok:
    return
  let headTarget = readHeadTarget(store)
  var headOid = ""
  var headBranch = ""
  var headDetached = false
  var headKnown = false
  if headTarget.kind == "symref":
    for rf in allRefs.refs:
      if rf.fullName == headTarget.value:
        headOid = rf.oid
        headKnown = true
        break
    if headTarget.value.startsWith("refs/heads/"):
      headBranch = headTarget.value["refs/heads/".len .. ^1]
    if headKnown:
      headDetached = false
  elif headTarget.kind == "oid":
    headOid = headTarget.value
    headDetached = true
    headKnown = true
  var headName = "HEAD"
  if headKnown and not headDetached and headBranch.len > 0:
    headName = "HEAD -> " & headBranch

  var starts: seq[string] = @[]
  if allBranches:
    for rf in allRefs.refs:
      if rf.fullName.startsWith("refs/heads/") or
          rf.fullName.startsWith("refs/remotes/") or
          rf.fullName.startsWith("refs/tags/") or
          rf.fullName == "refs/stash":
        if rf.oid.len == 40 and rf.oid notin starts:
          starts.add rf.oid
    if headOid.len == 40 and headOid notin starts:
      starts.add headOid
  elif branch.len > 0:
    var found = false
    var wanted: seq[string] = @[]
    if branch.startsWith("refs/"):
      wanted.add branch
    else:
      wanted.add "refs/heads/" & branch
      wanted.add "refs/remotes/" & branch
      wanted.add "refs/tags/" & branch
    for name in wanted:
      for rf in allRefs.refs:
        if rf.fullName == name and rf.oid.len == 40:
          if rf.fullName.startsWith("refs/tags/") or true:
            starts.add rf.oid
            found = true
            break
      if found:
        break
    if not found:
      let resolved = resolveCommitish(store, branch, cache)
      if not resolved.ok:
        return
      starts.add resolved.oid
  else:
    if not headKnown:
      # Unborn HEAD: an existing repository with no commits is a valid empty log.
      if headTarget.kind == "symref":
        result.ok = true
      return
    starts.add headOid

  var decoMap = initTable[string, seq[string]]()
  for rf in allRefs.refs:
    if rf.oid.len != 40:
      continue
    var name = rf.fullName
    if name.startsWith("refs/heads/"):
      name = name["refs/heads/".len .. ^1]
    elif name.startsWith("refs/remotes/"):
      name = name["refs/remotes/".len .. ^1]
    elif name.startsWith("refs/tags/"):
      name = "tag: " & name["refs/tags/".len .. ^1]
    decoMap.mgetOrPut(rf.oid, @[]).add name

  var visited = initTable[string, bool]()
  var heap = CommitHeap()
  var order = 0
  for s in starts:
    if visited.hasKey(s):
      continue
    let c = readCommit(store, s, cache)
    if not c.ok:
      # A ref pointed at a non-commit object (e.g. notes/stash oddity) or an
      # unsupported object store.
      if not allBranches:
        return
      continue
    visited[s] = true
    heap.heapPush WalkItem(commit: c, order: order)
    inc order

  proc pushParents(c: NativeCommit): bool =
    for p in c.parents:
      if visited.hasKey(p):
        continue
      let pc = readCommit(store, p, cache)
      if not pc.ok:
        return false
      visited[p] = true
      heap.heapPush WalkItem(commit: pc, order: order)
      inc order
    true

  var commits: seq[Commit] = @[]
  var hasMore = false
  var skipping = cursor.len > 0
  while heap.items.len > 0:
    let item = heap.heapPop()
    let nc = item.commit
    if not pushParents(nc):
      return
    if skipping:
      if nc.hash == cursor or nc.hash.startsWith(cursor):
        skipping = false
      continue
    if commits.len >= targetLimit:
      hasMore = true
      break
    var c = commitToWire(nc)
    if decoMap.hasKey(c.hash):
      c.refs = decoMap[c.hash]
    if headOid.len == 40 and c.hash == headOid:
      if headName notin c.refs:
        c.refs.insert(headName, 0)
      if headName.startsWith("HEAD -> "):
        let branchName = headName["HEAD -> ".len .. ^1]
        var kept: seq[string]
        for r in c.refs:
          if r != branchName:
            kept.add r
        c.refs = kept
    if c.refs.len > 1:
      c.refs.sort(refsSortCmp)
    commits.add c

  result.ok = true
  result.commits = commits
  result.hasMore = hasMore
  if hasMore and commits.len > 0:
    result.nextCursor = commits[^1].hash

# --- tree diff for commit file lists --------------------------------------

type
  TreeDeltaKind = enum
    tdkAdd, tdkDelete, tdkModify, tdkRename

  TreeDelta = object
    kind: TreeDeltaKind
    oldPath, newPath: string
    oldOid, newOid: string
    oldMode, newMode: uint32

proc flatTree(store: RepoStore, cache: ObjectCache, treeOid, prefix: string,
              kind: TreeDeltaKind, outDeltas: var seq[TreeDelta],
              ok: var bool) =
  if not ok:
    return
  let entries = readTree(store, treeOid, cache)
  if entries.len == 0:
    # Distinguish an empty tree from a read failure.
    let obj = readObject(store, treeOid, cache)
    if not obj.ok or obj.obj.kind != gokTree:
      ok = false
      return
  for e in entries:
    let path = if prefix.len > 0: prefix & "/" & e.name else: e.name
    if e.isTree:
      flatTree(store, cache, e.oid, path, kind, outDeltas, ok)
    else:
      let typ = e.mode and 0o170000'u32
      if typ == 0o160000'u32:
        # Submodule (gitlink) entries need Git's subproject handling.
        ok = false
        return
      if kind == tdkAdd:
        outDeltas.add TreeDelta(kind: tdkAdd, newPath: path, newOid: e.oid,
                                newMode: e.mode)
      else:
        outDeltas.add TreeDelta(kind: tdkDelete, oldPath: path, oldOid: e.oid,
                                oldMode: e.mode)

proc diffTrees(store: RepoStore, cache: ObjectCache, oldTree, newTree,
               prefix: string, outDeltas: var seq[TreeDelta],
               ok: var bool) =
  if not ok or oldTree == newTree:
    return
  var oldEntries: seq[TreeEntry] = @[]
  var newEntries: seq[TreeEntry] = @[]
  if oldTree.len == 40:
    oldEntries = readTree(store, oldTree, cache)
    if oldEntries.len == 0:
      let obj = readObject(store, oldTree, cache)
      if not obj.ok or obj.obj.kind != gokTree:
        ok = false
        return
  if newTree.len == 40:
    newEntries = readTree(store, newTree, cache)
    if newEntries.len == 0:
      let obj = readObject(store, newTree, cache)
      if not obj.ok or obj.obj.kind != gokTree:
        ok = false
        return
  var oldIdx = initTable[string, int](max(4, oldEntries.len * 2))
  for i, e in oldEntries:
    oldIdx[e.name] = i
  var matched = newSeq[bool](oldEntries.len)
  for ne in newEntries:
    if oldIdx.hasKey(ne.name):
      let oi = oldIdx[ne.name]
      matched[oi] = true
      let oe = oldEntries[oi]
      if oe.isTree and ne.isTree:
        if oe.oid != ne.oid:
          let path = if prefix.len > 0: prefix & "/" & ne.name else: ne.name
          diffTrees(store, cache, oe.oid, ne.oid, path, outDeltas, ok)
      elif not oe.isTree and not ne.isTree:
        if oe.oid != ne.oid or oe.mode != ne.mode:
          let typO = oe.mode and 0o170000'u32
          let typN = ne.mode and 0o170000'u32
          if typO == 0o160000'u32 or typN == 0o160000'u32:
            ok = false
            return
          let path = if prefix.len > 0: prefix & "/" & ne.name else: ne.name
          outDeltas.add TreeDelta(kind: tdkModify, oldPath: path, newPath: path,
                                  oldOid: oe.oid, newOid: ne.oid,
                                  oldMode: oe.mode, newMode: ne.mode)
      else:
        # Tree <-> file type change: let Git decide exact name-status quirks.
        ok = false
        return
    else:
      let path = if prefix.len > 0: prefix & "/" & ne.name else: ne.name
      if ne.isTree:
        flatTree(store, cache, ne.oid, path, tdkAdd, outDeltas, ok)
      else:
        let typ = ne.mode and 0o170000'u32
        if typ == 0o160000'u32:
          ok = false
          return
        outDeltas.add TreeDelta(kind: tdkAdd, newPath: path, newOid: ne.oid,
                                newMode: ne.mode)
  for i, oe in oldEntries:
    if matched[i]:
      continue
    let path = if prefix.len > 0: prefix & "/" & oe.name else: oe.name
    if oe.isTree:
      flatTree(store, cache, oe.oid, path, tdkDelete, outDeltas, ok)
    else:
      let typ = oe.mode and 0o170000'u32
      if typ == 0o160000'u32:
        ok = false
        return
      outDeltas.add TreeDelta(kind: tdkDelete, oldPath: path, oldOid: oe.oid,
                              oldMode: oe.mode)
  if not ok:
    return

proc readBlob(store: RepoStore, cache: ObjectCache, oid: string,
              data: var string): bool =
  if oid.len == 0:
    data = ""
    return true
  let res = readObject(store, oid, cache)
  if not res.ok or res.obj.kind != gokBlob:
    return false
  data = res.obj.data
  true

proc commitTreeInfo(store: RepoStore, cache: ObjectCache, commitOid: string,
                    treeOid: var string, parentTreeOid: var string): bool =
  ## Reads a commit and its first parent's tree (empty when root).
  let c = readCommit(store, commitOid, cache)
  if not c.ok:
    return false
  treeOid = c.tree
  parentTreeOid = ""
  if c.parents.len > 0:
    let p = readCommit(store, c.parents[0], cache)
    if not p.ok:
      return false
    parentTreeOid = p.tree
  true

proc commitFilesNative*(repoPath, hash: string,
                        light = false): CommitFilesResult =
  if not isHexOid(hash):
    return
  let store = openStore(repoPath)
  if store == nil:
    return
  defer: closeStore(store)
  let cache = newObjectCache()
  var newTree, oldTree: string
  if not commitTreeInfo(store, cache, normalizeOid(hash), newTree, oldTree):
    return
  var deltas: seq[TreeDelta] = @[]
  var ok = true
  diffTrees(store, cache, oldTree, newTree, "", deltas, ok)
  if not ok:
    return
  # Rename detection: pair exact-content renames (same blob id) in-process.
  # Git's rename pass starts with the same exact-id matching; any leftover
  # adds/deletes may still be similar-content renames, so fall back to Git.
  var hasAdd = false
  var hasDelete = false
  for d in deltas:
    if d.kind == tdkAdd: hasAdd = true
    elif d.kind == tdkDelete: hasDelete = true
  if hasAdd and hasDelete:
    var addIdx: seq[int] = @[]
    var delIdx: seq[int] = @[]
    var delByOid = initTable[string, seq[int]]()
    for idx, d in deltas:
      if d.kind == tdkAdd:
        addIdx.add idx
      elif d.kind == tdkDelete:
        delIdx.add idx
        delByOid.mgetOrPut(d.oldOid, @[]).add idx
    var matchedDel = newSeq[bool](deltas.len)
    var paired: seq[TreeDelta] = @[]
    var leftoverAdds = 0
    for idx in addIdx:
      let a = deltas[idx]
      if delByOid.hasKey(a.newOid) and delByOid[a.newOid].len > 0:
        let di = delByOid[a.newOid].pop()
        matchedDel[di] = true
        let de = deltas[di]
        paired.add TreeDelta(kind: tdkRename, oldPath: de.oldPath,
                             newPath: a.newPath, oldOid: de.oldOid,
                             newOid: a.newOid, oldMode: de.oldMode,
                             newMode: a.newMode)
      else:
        inc leftoverAdds
    var leftoverDels = 0
    for idx in delIdx:
      if not matchedDel[idx]:
        inc leftoverDels
    if leftoverAdds > 0 or leftoverDels > 0:
      return
    var next: seq[TreeDelta] = newSeqOfCap[TreeDelta](deltas.len)
    for idx, d in deltas:
      if d.kind == tdkModify:
        next.add d
    next.add paired
    deltas = next
  if deltas.len > 20_000:
    return
  deltas.sort(proc(a, b: TreeDelta): int =
    let pa = if a.kind == tdkDelete: a.oldPath else: a.newPath
    let pb = if b.kind == tdkDelete: b.oldPath else: b.newPath
    cmp(pa, pb))

  var entries: seq[FileEntry] = newSeqOfCap[FileEntry](deltas.len)
  for d in deltas:
    let path = if d.kind == tdkDelete: d.oldPath else: d.newPath
    var entry = FileEntry(group: "commit", path: sanitizeUtf8(path))
    case d.kind
    of tdkAdd: entry.status = "A"
    of tdkDelete: entry.status = "D"
    of tdkModify: entry.status = "M"
    of tdkRename:
      entry.status = "R"
      if d.oldPath != d.newPath:
        entry.oldPath = sanitizeUtf8(d.oldPath)
    if light:
      # Paths/statuses are enough to paint the tree and open the first diff;
      # line stats are fetched separately so large commits stay responsive.
      entry.additions = -1
      entry.deletions = -1
    else:
      var oldData = ""
      var newData = ""
      if not readBlob(store, cache, d.oldOid, oldData):
        return
      if not readBlob(store, cache, d.newOid, newData):
        return
      if isBinaryData(oldData) or isBinaryData(newData):
        entry.binary = true
        entry.additions = 0
        entry.deletions = 0
      elif d.oldOid == d.newOid:
        entry.additions = 0
        entry.deletions = 0
      else:
        let outcome = diffCounts(oldData, newData)
        if not outcome.ok:
          return
        entry.additions = outcome.additions
        entry.deletions = outcome.deletions
    entries.add entry
  result.ok = true
  result.files = entries

# --- single-file diffs -----------------------------------------------------

proc makeSingleFileDiff(store: RepoStore, cache: ObjectCache,
                        oldOid, newOid: string, path, oldPath, status: string,
                        ignoreWhitespace: bool, contextLines: int,
                        oldMode, newMode: uint32): DiffResultNative =
  let oldTyp = oldMode and 0o170000'u32
  let newTyp = newMode and 0o170000'u32
  if oldTyp == 0o160000'u32 or newTyp == 0o160000'u32:
    return
  var oldData = ""
  var newData = ""
  if not readBlob(store, cache, oldOid, oldData):
    return
  if not readBlob(store, cache, newOid, newData):
    return
  var d = DiffFile(
    path: sanitizeUtf8(path),
    oldPath: sanitizeUtf8(if oldPath.len > 0: oldPath else: path),
    status: status,
    size: -1,
  )
  let binary = isBinaryData(oldData) or isBinaryData(newData)
  if binary:
    d.binary = true
    d.size = int64(max(oldData.len, newData.len))
    result.ok = true
    result.diff = d
    return
  if oldOid == newOid:
    # Mode-only change: content is identical.
    result.ok = true
    result.diff = d
    return
  let outcome = diffText(oldData, newData, max(0, contextLines),
                         ignoreWhitespace)
  if not outcome.ok:
    return
  d.additions = outcome.additions
  d.deletions = outcome.deletions
  d.hunks = outcome.hunks
  result.ok = true
  result.diff = d

proc lookupForDiff(store: RepoStore, cache: ObjectCache, treeOid, path: string):
    tuple[ok: bool, found: bool, entry: TreeEntry] =
  if treeOid.len != 40:
    return (true, false, TreeEntry())
  let lookup = lookupTreePath(store, treeOid, path, cache)
  if not lookup.found:
    # Distinguish missing path from unreadable tree: verify root tree reads.
    let obj = readObject(store, treeOid, cache)
    if not obj.ok or obj.obj.kind != gokTree:
      return (false, false, TreeEntry())
    return (true, false, TreeEntry())
  if lookup.entry.isTree:
    # Directory / nested repo paths keep the CLI behaviour.
    return (false, false, TreeEntry())
  (true, true, lookup.entry)

proc diffOfCommitNative*(repoPath, hash, filePath: string,
                         ignoreWhitespace = false,
                         contextLines = 3,
                         oldPathHint = ""): DiffResultNative =
  if not isHexOid(hash) or filePath.len == 0 or filePath.endsWith("/"):
    return
  let store = openStore(repoPath)
  if store == nil:
    return
  defer: closeStore(store)
  let cache = newObjectCache()
  var newTree, oldTree: string
  if not commitTreeInfo(store, cache, normalizeOid(hash), newTree, oldTree):
    return
  let newLook = lookupForDiff(store, cache, newTree, filePath)
  if not newLook.ok:
    return
  let oldLook = lookupForDiff(store, cache, oldTree, filePath)
  if not oldLook.ok:
    return

  var oldOid = ""
  var newOid = ""
  var oldMode = 0'u32
  var newMode = 0'u32
  var status = "M"
  let diffPath = filePath
  var oldPath = filePath
  if newLook.found and oldLook.found:
    oldOid = oldLook.entry.oid
    newOid = newLook.entry.oid
    oldMode = oldLook.entry.mode
    newMode = newLook.entry.mode
  elif newLook.found:
    newOid = newLook.entry.oid
    newMode = newLook.entry.mode
    var renamed = false
    if oldPathHint.len > 0 and oldPathHint != filePath and oldTree.len == 40:
      let hintLook = lookupForDiff(store, cache, oldTree, oldPathHint)
      if hintLook.ok and hintLook.found and not hintLook.entry.isTree:
        status = "R"
        oldOid = hintLook.entry.oid
        oldMode = hintLook.entry.mode
        oldPath = oldPathHint
        renamed = true
    if not renamed:
      status = "A"
  elif oldLook.found:
    status = "D"
    oldOid = oldLook.entry.oid
    oldMode = oldLook.entry.mode
  else:
    # Path missing on both sides (rename with a different target path):
    # let the CLI run rename detection.
    return
  result = makeSingleFileDiff(store, cache, oldOid, newOid, diffPath, oldPath,
                              status, ignoreWhitespace, contextLines,
                              oldMode, newMode)

proc diffOfRangeNative*(repoPath, baseRev, headRev, filePath: string,
                        ignoreWhitespace = false,
                        contextLines = 3,
                        oldPathHint = ""): DiffResultNative =
  if filePath.len == 0 or filePath.endsWith("/"):
    return
  let store = openStore(repoPath)
  if store == nil:
    return
  defer: closeStore(store)
  let cache = newObjectCache()
  let baseRes = resolveCommitish(store, baseRev, cache)
  if not baseRes.ok:
    return
  let headRes = resolveCommitish(store, headRev, cache)
  if not headRes.ok:
    return
  let baseCommit = readCommit(store, baseRes.oid, cache)
  let headCommit = readCommit(store, headRes.oid, cache)
  if not baseCommit.ok or not headCommit.ok:
    return
  let oldLook = lookupForDiff(store, cache, baseCommit.tree, filePath)
  if not oldLook.ok:
    return
  let newLook = lookupForDiff(store, cache, headCommit.tree, filePath)
  if not newLook.ok:
    return
  if not oldLook.found and not newLook.found:
    return
  var oldOid = ""
  var newOid = ""
  var oldMode = 0'u32
  var newMode = 0'u32
  var status = "M"
  var oldPath = filePath
  if oldLook.found and newLook.found:
    oldOid = oldLook.entry.oid
    newOid = newLook.entry.oid
    oldMode = oldLook.entry.mode
    newMode = newLook.entry.mode
  elif newLook.found:
    newOid = newLook.entry.oid
    newMode = newLook.entry.mode
    var renamed = false
    if oldPathHint.len > 0 and oldPathHint != filePath and baseCommit.tree.len == 40:
      let hintLook = lookupForDiff(store, cache, baseCommit.tree, oldPathHint)
      if hintLook.ok and hintLook.found and not hintLook.entry.isTree:
        status = "R"
        oldOid = hintLook.entry.oid
        oldMode = hintLook.entry.mode
        oldPath = oldPathHint
        renamed = true
    if not renamed:
      status = "A"
  else:
    status = "D"
    oldOid = oldLook.entry.oid
    oldMode = oldLook.entry.mode
  result = makeSingleFileDiff(store, cache, oldOid, newOid, filePath, oldPath,
                              status, ignoreWhitespace, contextLines,
                              oldMode, newMode)

# --- refs / parents --------------------------------------------------------

proc refsOfNativeRepo*(repoPath: string): RefsResult =
  let store = openStore(repoPath)
  if store == nil:
    return
  defer: closeStore(store)
  let cache = newObjectCache()
  let res = refsOfNative(store, cache)
  if not res.ok:
    return
  result.ok = true
  result.refs = res.refs

proc parentsOfNative*(repoPath, hash: string): tuple[ok: bool, parents: seq[string]] =
  if not isHexOid(hash):
    return
  let store = openStore(repoPath)
  if store == nil:
    return
  defer: closeStore(store)
  let cache = newObjectCache()
  let c = readCommit(store, normalizeOid(hash), cache)
  if not c.ok:
    return
  result.ok = true
  result.parents = c.parents

proc headOfNative*(repoPath: string): tuple[ok: bool, oid: string, branch: string,
    detached: bool] =
  let store = openStore(repoPath)
  if store == nil:
    return
  defer: closeStore(store)
  let cache = newObjectCache()
  let info = headInfo(store, cache)
  if not info.ok:
    return
  (true, info.oid, info.branch, info.detached)

proc blobAtRevNative*(repoPath, rev, filePath: string,
                      maxBytes = 0): tuple[ok: bool, found: bool,
                      tooLarge: bool, data: string] =
  ## Read a raw blob (no UTF-8 sanitising) at `rev:filePath`. Used by image
  ## diff previews to avoid spawning `git cat-file` per side.
  if filePath.len == 0 or filePath.endsWith("/"):
    return
  let store = openStore(repoPath)
  if store == nil:
    return
  defer: closeStore(store)
  let cache = newObjectCache()
  let resolved = resolveCommitish(store, rev, cache)
  if not resolved.ok:
    return
  let commit = readCommit(store, resolved.oid, cache)
  if not commit.ok:
    return
  let lookup = lookupForDiff(store, cache, commit.tree, filePath)
  if not lookup.ok:
    return
  if not lookup.found:
    return (true, false, false, "")
  let res = readObject(store, lookup.entry.oid, cache)
  if not res.ok or res.obj.kind != gokBlob:
    return
  if maxBytes > 0 and res.obj.data.len > maxBytes:
    return (true, true, true, "")
  (true, true, false, res.obj.data)
