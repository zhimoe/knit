## Repo discovery with dirMtimes incremental cache (docs/04 §3.1, docs/07 M1.3).
##
## Deliberately filesystem-only: `git` is never spawned to decide "is this a
## repo". Status is a separate concurrent call so the sidebar can paint before
## any git work runs.

import std/[algorithm, monotimes, os, strutils, tables, times]

import ./[gitops, store, types]

type
  ScanResult* = object
    repos*: seq[Repo]
    scanned*: int
    skipped*: int
    reusedDirs*: int
    ms*: int64
    dirMtimes*: Table[string, int64]
    dirSubdirs*: Table[string, seq[string]]

proc isRepoDir*(dir: string): bool =
  ## A repo has `.git` as a directory (normal) or a file (worktree/submodule).
  dirExists(dir / ".git") or fileExists(dir / ".git")

proc repoEntry*(path: string): Repo =
  ## Minimal entry before `Repo.status` fills branch/dirty fields.
  Repo(id: repoId(path), name: path.lastPathPart, path: normalizePath(path),
       ahead: -1, behind: -1, lang: "—")

proc skippedName(name: string, globs: seq[string]): bool =
  if name.len == 0:
    return true
  if name == ".git":
    return true
  if name.startsWith("."):
    return true            # hidden dirs are skipped by default (docs/04 §3.1)
  when defined(windows):
    # Skip Windows system/profile noise if a user explicitly picks a drive or home dir.
    let low = name.toLowerAscii()
    if low in ["appdata", "$recycle.bin", "system volume information", "windows", "programdata"]:
      return true
  for glob in globs:
    if name == glob:
      return true
  false

proc dirMtimeMs(dir: string): int64 =
  try:
    let t = getLastModificationTime(dir)
    result = t.toUnix * 1000 + (t.nanosecond div 1_000_000).int64
  except OSError:
    result = 0

proc scanInto(dir: string, depth: int, globs: seq[string],
              prevMtimes: Table[string, int64],
              prevSubdirs: Table[string, seq[string]],
              prevReposByParent: Table[string, seq[Repo]],
              useCache: bool,
              res: var ScanResult) =
  ## `depth` is the deepest directory level inspected, root = level 0.
  ## A repo is discovered when its parent is inspected, so depth 2 covers
  ## both `<root>/<repo>` (level 1) and `<root>/<lang>/<repo>` (level 2).
  if depth < 1 or not dirExists(dir):
    return
  let normDir = normalizePath(dir)
  let mtime = dirMtimeMs(dir)
  res.dirMtimes[normDir] = mtime

  # Incremental shortcut: when a directory's mtime is unchanged, its immediate
  # entries are unchanged — skip `walkDir`, keep its direct repos (verifying
  # `.git` still exists), and only recurse into its previously known non-repo
  # subdirectories (whose own mtimes may have changed).
  if useCache and mtime > 0 and prevMtimes.hasKey(normDir) and
      prevMtimes[normDir] == mtime and prevSubdirs.hasKey(normDir):
    inc res.reusedDirs
    let directRepos = prevReposByParent.getOrDefault(normDir)
    var stillValid = true
    for r in directRepos:
      if not isRepoDir(r.path):
        stillValid = false
        break
    if stillValid:
      for r in directRepos:
        res.repos.add r
      let subdirs = prevSubdirs[normDir]
      var keptSubdirs: seq[string]
      for sub in subdirs:
        if isRepoDir(sub):
          inc res.scanned
          res.repos.add Repo(
            id: repoId(sub),
            name: sub.lastPathPart,
            path: normalizePath(sub),
            ahead: -1,
            behind: -1,
            lang: "—")
        else:
          keptSubdirs.add sub
          if depth > 1:
            scanInto(sub, depth - 1, globs, prevMtimes, prevSubdirs,
                     prevReposByParent, useCache, res)
      res.dirSubdirs[normDir] = keptSubdirs
      return

  inc res.scanned
  var names: seq[string]
  try:
    for kind, path in walkDir(dir, relative = false, checkDir = true):
      if kind == pcDir:
        names.add path
  except OSError:
    inc res.skipped
    return
  names.sort()
  var subdirs: seq[string]
  for child in names:
    let name = child.lastPathPart
    if skippedName(name, globs):
      inc res.skipped
      continue
    if isRepoDir(child):
      inc res.scanned          # visited, but we stop here: no descent into repos
      var repo = Repo(
        id: repoId(child),
        name: name,
        path: normalizePath(child),
        ahead: -1,
        behind: -1,
        lang: "—")
      res.repos.add repo
      # Found a repo: do not descend (nested repos stay invisible on purpose).
      continue
    let normChild = normalizePath(child)
    subdirs.add normChild
    if depth > 1:
      scanInto(child, depth - 1, globs, prevMtimes, prevSubdirs,
               prevReposByParent, useCache, res)
  res.dirSubdirs[normDir] = subdirs

proc samePathOrFile(a, b: string): bool =
  ## True when two paths name the same directory. `sameFile` resolves Windows
  ## 8.3 short-name aliases (`RUNNER~1` vs `runneradmin`) that string
  ## normalization cannot reconcile.
  if normalizePath(a) == normalizePath(b):
    return true
  try:
    sameFile(a, b)
  except OSError:
    false

proc scanIncremental*(root: string, excludeGlobs: seq[string], depth: int,
                      prev: IndexCache): ScanResult =
  ## Scan `root`, skipping `walkDir` on directories whose mtime matches `prev`.
  let start = getMonoTime()
  if not dirExists(root):
    result.ms = 0
    return
  let cacheUsable = pathKey(prev.root) == pathKey(root) and
                    prev.scanDepth == depth and
                    prev.excludeGlobs == excludeGlobs and
                    prev.dirMtimes.len > 0
  var reposByParent: Table[string, seq[Repo]]
  if cacheUsable:
    for r in prev.repos:
      let p = normalizePath(r.path.parentDir)
      reposByParent.mgetOrPut(p, @[]).add r
  scanInto(root, depth, excludeGlobs, prev.dirMtimes, prev.dirSubdirs,
           reposByParent, cacheUsable, result)
  # Also discover active Knit Hand worktrees under `<root>/.knit/hands/` (docs/05 §1),
  # which are deliberately outside regular repos and hidden under `.knit/`.
  let handsDir = root / ".knit" / "hands"
  if dirExists(handsDir):
    var seen: Table[string, bool]
    for r in result.repos:
      seen[r.path] = true
    try:
      for kind, child in walkDir(handsDir, relative = false, checkDir = true):
        if kind == pcDir and isRepoDir(child):
          let normChild = normalizePath(child)
          if not seen.hasKey(normChild):
            seen[normChild] = true
            let wtMeta = detectWorktreeMeta(child)
            var parentPath = wtMeta.worktreeOf
            if parentPath.len > 0:
              # Git may write the parent path with its long form while the
              # workspace root came from an 8.3 short path (common on Windows
              # CI). Compare by file identity so `worktreeOf` always uses the
              # exact path already assigned to the parent repo.
              for r in result.repos:
                if samePathOrFile(parentPath, r.path):
                  parentPath = r.path
                  break
            result.repos.add Repo(
              id: repoId(child),
              name: child.lastPathPart,
              path: normChild,
              ahead: -1,
              behind: -1,
              lang: "—",
              worktreeOf: parentPath,
              handId: wtMeta.handId)
    except OSError:
      discard
  result.repos.sort(proc(a, b: Repo): int = cmp(a.path, b.path))
  result.ms = (getMonoTime() - start).inMilliseconds

proc scan*(root: string, excludeGlobs: seq[string], depth = 2): ScanResult =
  let empty = IndexCache()
  scanIncremental(root, excludeGlobs, depth, empty)

proc scanWorkspace*(root: string, extraRoots: seq[string],
                    excludeGlobs: seq[string], depth: int,
                    prev: IndexCache): ScanResult =
  ## Scan the primary root incrementally, then merge manually added roots.
  ## An added path that is itself a repo contributes only that repo; any other
  ## path is scanned with the same depth/exclusions. Results are deduped by
  ## normalized path, so added roots nested in the main root are safe.
  ##
  ## Extra roots are rescanned in full because their dirMtimes are not part of
  ## the main index cache; depth is small (default 2), so this stays cheap.
  let start = getMonoTime()
  var seen: Table[string, bool]
  var main = ScanResult()
  if root.len > 0 and dirExists(root):
    main = scanIncremental(root, excludeGlobs, depth, prev)
  result.scanned = main.scanned
  result.skipped = main.skipped
  result.reusedDirs = main.reusedDirs
  result.dirMtimes = main.dirMtimes
  result.dirSubdirs = main.dirSubdirs
  if prev.repos.len > 0:
    var prevLangs = initTable[string, string]()
    for r in prev.repos:
      if r.lang.len > 0 and r.lang != "—":
        prevLangs[pathKey(r.path)] = r.lang
    if prevLangs.len > 0:
      for repo in main.repos.mitems:
        if repo.lang == "—":
          let pk = pathKey(repo.path)
          if prevLangs.hasKey(pk):
            repo.lang = prevLangs[pk]
  for repo in main.repos:
    seen[pathKey(repo.path)] = true
    result.repos.add repo

  for extra in extraRoots:
    let normExtra = normalizePath(extra.strip())
    if normExtra.len == 0:
      continue
    if not dirExists(normExtra):
      inc result.skipped
      continue
    if root.len > 0 and pathKey(normExtra) == pathKey(root):
      continue
    if isRepoDir(normExtra):
      let key = pathKey(normExtra)
      if not seen.hasKey(key):
        seen[key] = true
        result.repos.add repoEntry(normExtra)
        inc result.scanned
      continue
    let scanned = scanIncremental(normExtra, excludeGlobs, depth, IndexCache())
    result.scanned += scanned.scanned
    result.skipped += scanned.skipped
    result.reusedDirs += scanned.reusedDirs
    for repo in scanned.repos:
      let key = pathKey(repo.path)
      if not seen.hasKey(key):
        seen[key] = true
        result.repos.add repo

  result.repos.sort(proc(a, b: Repo): int = cmp(a.path, b.path))
  result.ms = (getMonoTime() - start).inMilliseconds

proc withStatus*(repos: seq[Repo]): seq[Repo] =
  ## Fill branch/head/dirty for each repo (in-process via libgit2 when linked).
  result = @[]
  for repo in repos:
    var filled = statusOf(repo.path)
    if filled.id.len == 0:
      filled.id = repo.id
    if filled.name.len == 0:
      filled.name = repo.name
    result.add filled
