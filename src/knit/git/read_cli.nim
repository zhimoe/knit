## Read-only git operations: libgit2 dispatch + git CLI parsers (status, log, refs, blame, reflog).

import std/[algorithm, os, strutils, tables]

import ../types
import ../gitnative
import ./runner
when defined(knitLibgit2):
  import ../gitlib

type
  ReflogEntry* = object
    hash*: string
    shortHash*: string
    selector*: string
    action*: string
    epochMs*: int64

# --- status ---------------------------------------------------------------

proc bumpStatus(dirty: var Dirty, xy: string) =
  if xy.len < 2:
    return
  let indexSt = xy[0]
  let workTreeSt = xy[1]
  if indexSt in {'M', 'T', 'R', 'C', 'A', 'D'}:
    inc dirty.staged
  if workTreeSt in {'M', 'T', 'D'}:
    inc dirty.unstaged

proc parseStatusV2*(raw: string): tuple[branch: string, detached: bool,
    head: string, ahead: int, behind: int, dirty: Dirty] =
  ## `git status --porcelain=v2 --branch -z`, NUL-separated.
  result.ahead = -1
  result.behind = -1
  let records = raw.split('\0')
  var i = 0
  while i < records.len:
    let rec = records[i]
    inc i
    if rec.len == 0:
      continue
    if rec[0] == '#':
      let rest = rec[2 .. ^1]
      if rest.startsWith("branch.oid "):
        result.head = rest["branch.oid ".len .. ^1]
        if result.head == "(initial)":
          result.head = ""
      elif rest.startsWith("branch.head "):
        let name = rest["branch.head ".len .. ^1]
        if name == "(detached)":
          result.detached = true
        else:
          result.branch = name
      elif rest.startsWith("branch.ab "):
        let parts = rest["branch.ab ".len .. ^1].splitWhitespace()
        if parts.len == 2:
          try:
            result.ahead = parseInt(parts[0].replace("+", ""))
            result.behind = parseInt(parts[1].replace("-", ""))
          except ValueError:
            discard
      continue
    case rec[0]
    of '1', '2':
      let sp = rec.find(' ')
      if sp > 0 and sp + 3 <= rec.len:
        bumpStatus(result.dirty, rec[sp + 1 .. sp + 2])
      if rec[0] == '2':
        inc i   # rename/copy records carry the original path as the next record
    of 'u':
      inc result.dirty.conflicted
    of '?':
      inc result.dirty.untracked
    else:
      discard

proc lastCommitAtOf*(repoPath: string): int64 =
  ## Read the last `logs/HEAD` line — pure filesystem, no git process (the
  ## sidebar repaints 30 repos and cannot afford 30 more spawns).
  let gitDir = gitDirOf(repoPath)
  if gitDir.len == 0:
    return 0
  let logPath = gitDir / "logs" / "HEAD"
  if not fileExists(logPath):
    return 0
  try:
    # Read only the tail: logs/HEAD can grow to megabytes in active repos.
    let f = open(logPath, fmRead)
    defer: f.close()
    let size = f.getFileSize()
    const TailBytes = 16384
    let start = max(0'i64, size - TailBytes)
    f.setFilePos(start)
    var text = newString(int(size - start))
    if text.len > 0:
      let got = f.readBuffer(addr text[0], text.len)
      text.setLen(got)
    var last = ""
    var foundBoundary = false
    var endPos = text.len
    var lineStart = endPos
    while lineStart > 0:
      if text[lineStart - 1] == '\n':
        if endPos > lineStart:
          last = text[lineStart ..< endPos]
          foundBoundary = true
          break
        endPos = lineStart - 1
      dec lineStart
    if not foundBoundary:
      if start > 0:
        # A single reflog line longer than the tail window: read the whole file
        # rather than parsing a truncated line.
        let whole = readFile(logPath)
        for line in whole.splitLines():
          if line.len > 0:
            last = line
      elif endPos > 0:
        last = text[0 ..< endPos]
    # <old> <new> author <name> <email> <ts> <tz>\t<message>
    let tab = last.rfind('\t')
    let head = if tab >= 0: last[0 ..< tab] else: last
    let parts = head.splitWhitespace()
    if parts.len >= 5:
      let ts = parseInt(parts[^2])
      return ts.int64 * 1000
  except CatchableError:
    discard
  return 0

proc statusOfCli*(repoPath: string): Repo =
  result.path = normalizePath(repoPath)
  result.name = repoPath.lastPathPart
  result.id = repoId(repoPath)
  result.lang = detectRepoLang(repoPath)
  let wtMeta = detectWorktreeMeta(repoPath)
  result.worktreeOf = wtMeta.worktreeOf
  result.handId = wtMeta.handId
  result.ahead = -1
  result.behind = -1
  let res = runGit(repoPath, ["status", "--porcelain=v2", "--branch", "-z"])
  if res.code != 0:
    result.error = res.error.strip()
    return
  let parsed = parseStatusV2(res.output)
  result.branch = parsed.branch
  result.detached = parsed.detached
  result.head = if parsed.head.len >= 7: parsed.head[0 ..< 7] else: parsed.head
  result.ahead = parsed.ahead
  result.behind = parsed.behind
  result.dirty = parsed.dirty
  result.lastCommitAt = lastCommitAtOf(repoPath)

proc statusOf*(repoPath: string): Repo =
  ## Read repository status (in-process libgit2 when linked, CLI fallback).
  when defined(knitLibgit2):
    statusOfLib(repoPath)
  else:
    statusOfCli(repoPath)

# --- log ------------------------------------------------------------------

proc parseLog*(raw: string): seq[Commit] =
  ## `git log -z --format=%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%s%x1f%b`
  for record in raw.split('\0'):
    if record.len == 0:
      continue
    let f = record.split('\x1f')
    if f.len < 7:
      continue
    var c = Commit(hash: f[0], shortHash: f[0][0 ..< 7], subject: f[5])
    c.parents = if f[1].len > 0: f[1].splitWhitespace() else: @[]
    c.authorName = f[2]
    c.authorEmail = f[3]
    try:
      c.committedAt = parseInt(f[4]).int64 * 1000
    except ValueError:
      c.committedAt = 0
    c.body = f[6].strip()
    if c.body.len > 600:
      c.body = truncateUtf8(c.body, 600) & "…"
    if c.subject.len > 300:
      c.subject = truncateUtf8(c.subject, 300) & "…"
    result.add c

proc refMap*(repoPath: string): seq[tuple[hash, name: string]] =
  let res = runGit(repoPath, ["for-each-ref",
    "--format=%(if)%(*objectname)%(then)%(*objectname)%(else)%(objectname)%(end)%1f%(refname)"])
  if res.code != 0:
    return @[]
  for line in res.output.splitLines():
    if line.len == 0:
      continue
    let parts = line.split('\x1f')
    if parts.len == 2:
      result.add (parts[0], parts[1])

proc cleanRefName(name: string): string =
  if name.startsWith("refs/heads/"):
    name["refs/heads/".len .. ^1]
  elif name.startsWith("refs/remotes/"):
    name["refs/remotes/".len .. ^1]
  elif name.startsWith("refs/tags/"):
    "tag: " & name["refs/tags/".len .. ^1]
  else:
    name

proc attachRefs*(commits: var seq[Commit], refs: seq[tuple[hash, name: string]]) =
  var exact = initTable[string, seq[string]]()
  var prefixes: seq[tuple[hash, name: string]] = @[]
  for entry in refs:
    if entry.hash.len == 40:
      exact.mgetOrPut(entry.hash, @[]).add cleanRefName(entry.name)
    else:
      prefixes.add (entry.hash, cleanRefName(entry.name))
  if exact.len > 0:
    for commit in commits.mitems:
      if exact.hasKey(commit.hash):
        commit.refs.add exact[commit.hash]
  if prefixes.len > 0:
    for entry in prefixes:
      for commit in commits.mitems:
        if commit.hash == entry.hash or commit.hash.startsWith(entry.hash):
          commit.refs.add entry.name
          break

proc logOfCli*(repoPath: string, limit: int, branch = "", allBranches = false,
               path = "", cursor = "", pickaxe = "",
               pickaxeRegex = false, offset = -1,
               author = "", since = "", query = ""): seq[Commit] =
  var args = @["-c", "i18n.logOutputEncoding=UTF-8",
               "log", "-z", "--no-color",
               "--format=%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%s%x1f%b"]
  if author.len > 0:
    args.add "--author=" & author
  if since.len > 0:
    args.add "--since=" & since
  if query.len > 0:
    args.add "--fixed-strings"
    args.add "--regexp-ignore-case"
    args.add "--grep=" & query
  if offset >= 0:
    if offset > 0:
      args.add "--skip=" & $offset
    args.add "-n"
    args.add $limit
  elif cursor.len == 0:
    args.add "-n"
    args.add $limit
  if path.len > 0:
    args.add "--follow"
  if pickaxe.len > 0:
    if pickaxeRegex:
      args.add "-G"
      args.add pickaxe
    else:
      args.add "-S"
      args.add pickaxe
  if allBranches:
    args.add "--all"
  elif branch.len > 0:
    args.add branch
  args.add "--"
  if path.len > 0:
    args.add path
  let res = runGit(repoPath, args)
  if res.code != 0:
    return @[]
  var allCommits = parseLog(res.output)
  if offset >= 0:
    result = allCommits[0 ..< min(allCommits.len, max(1, limit))]
  elif cursor.len > 0:
    var startIdx = -1
    for i, c in allCommits:
      if c.hash == cursor or c.hash.startsWith(cursor):
        startIdx = i + 1
        break
    if startIdx < 0 or startIdx >= allCommits.len:
      return @[]
    let stopIdx = min(allCommits.len, startIdx + max(1, limit))
    result = allCommits[startIdx ..< stopIdx]
  else:
    result = allCommits
  let refs = refMap(repoPath)
  attachRefs(result, refs)
  if result.len > 0:
    var headHash = ""
    let headOidRes = runGit(repoPath, ["rev-parse", "HEAD"], okCodes = @[0, 128])
    if headOidRes.code == 0:
      headHash = headOidRes.output.strip()
    var headName = "HEAD"
    let headRes = runGit(repoPath, ["rev-parse", "--abbrev-ref", "HEAD"], okCodes = @[0, 128])
    if headRes.code == 0:
      let name = headRes.output.strip()
      if name.len > 0 and name != "HEAD":
        headName = "HEAD -> " & name
    for commit in result.mitems:
      if headHash.len > 0 and commit.hash == headHash:
        if headName notin commit.refs:
          commit.refs.insert(headName, 0)
        if headName.startsWith("HEAD -> "):
          let branchName = headName["HEAD -> ".len .. ^1]
          var kept: seq[string]
          for refName in commit.refs:
            if refName != branchName:
              kept.add refName
          commit.refs = kept
      commit.refs.sort(proc(a, b: string): int =
        proc rank(name: string): int =
          if name.startsWith("HEAD"): 0
          elif name.startsWith("tag:"): 2
          elif '/' in name: 1
          else: 3
        cmp(rank(a), rank(b)))

proc logPage*(repoPath: string, limit: int, branch = "", allBranches = false,
              path = "", cursor = "", pickaxe = "",
              pickaxeRegex = false, offset = -1,
              author = "", since = "", query = ""): tuple[commits: seq[Commit],
              hasMore: bool, nextCursor: string] =
  ## Paginated log: in-process native reader (or libgit2) for normal/branch/all
  ## logs; Git CLI fallback for --follow, pickaxe, filters, or unsupported
  ## repositories.
  let plain = path.len == 0 and pickaxe.len == 0 and author.len == 0 and
              since.len == 0 and query.len == 0
  if plain:
    let native = logPageNative(repoPath, limit, branch, allBranches, cursor)
    if native.ok:
      return (native.commits, native.hasMore, native.nextCursor)
  when defined(knitLibgit2):
    if plain:
      return logOfLib(repoPath, limit, branch, allBranches, cursor)
  let fetched = logOfCli(repoPath, limit + 1, branch, allBranches, path, cursor,
                         pickaxe, pickaxeRegex, offset, author, since, query)
  if fetched.len > limit:
    result.commits = fetched[0 ..< limit]
    result.hasMore = true
    result.nextCursor = result.commits[^1].hash
  else:
    result.commits = fetched
    result.hasMore = false

proc logOf*(repoPath: string, limit: int, branch = "", allBranches = false,
            path = "", cursor = "", pickaxe = "",
            pickaxeRegex = false, offset = -1,
            author = "", since = "", query = ""): seq[Commit] =
  logPage(repoPath, limit, branch, allBranches, path, cursor, pickaxe,
          pickaxeRegex, offset, author, since, query).commits

# --- file lists -----------------------------------------------------------

type
  NumStat* = object
    additions*: int
    deletions*: int
    binary*: bool
    oldPath*: string

proc parseNumStatZ*(raw: string): seq[tuple[path, oldPath: string, s: NumStat]] =
  ## `git diff --numstat -z -M`: each record is `add\tdel\tpath\0`; for
  ## renames the path is empty and two NUL-separated paths follow.
  var parts = raw.split('\0')
  var i = 0
  while i < parts.len:
    let rec = parts[i]
    inc i
    if rec.len == 0:
      continue
    let fields = rec.split('\t')
    if fields.len < 3:
      continue
    var stat = NumStat(additions: -1, deletions: -1)
    if fields[0] == "-" or fields[1] == "-":
      stat.binary = true
      stat.additions = 0
      stat.deletions = 0
    else:
      try:
        stat.additions = parseInt(fields[0])
        stat.deletions = parseInt(fields[1])
      except ValueError:
        stat.additions = 0
        stat.deletions = 0
    var p = fields[2]
    if p.len == 0 and i + 1 < parts.len:
      # rename record: old path then new path
      stat.oldPath = parts[i]
      p = parts[i + 1]
      i += 2
    result.add (p, stat.oldPath, stat)

proc parseNumStatPlain(raw: string): seq[tuple[path, oldPath: string, s: NumStat]] =
  for line in raw.splitLines():
    if line.len == 0:
      continue
    let fields = line.split('\t')
    if fields.len < 3:
      continue
    var stat = NumStat(additions: -1, deletions: -1)
    if fields[0] == "-":
      stat.binary = true
      stat.additions = 0
      stat.deletions = 0
    else:
      try:
        stat.additions = parseInt(fields[0])
        stat.deletions = parseInt(fields[1])
      except ValueError:
        discard
    var p = fields[2]
    var oldPath = ""
    if " => " in p:
      let at = p.find(" => ")
      let before = p[0 ..< at]
      let after = p[at + 4 .. ^1]
      let slash = before.rfind('/')
      let base = if slash >= 0: before[0 .. slash] else: ""
      oldPath = before
      p = base & after
    result.add (p, oldPath, stat)

proc parseNumStat*(raw: string): seq[tuple[path, oldPath: string, s: NumStat]] =
  if raw.contains('\0'):
    parseNumStatZ(raw)
  else:
    parseNumStatPlain(raw)

proc readUntrackedCount(repoPath, path: string): NumStat =
  ## Untracked files have no diff; count lines unless it looks binary or oversized.
  const MaxCountBytes = 2 * 1024 * 1024
  let full = repoPath / path
  if not fileExists(full):
    return NumStat(additions: 0, deletions: 0)
  try:
    let sz = getFileSize(full)
    if sz > MaxCountBytes:
      let f = open(full, fmRead)
      defer: f.close()
      var head = newString(min(8192, sz.int))
      let n = f.readChars(head)
      head.setLen(n)
      return NumStat(additions: 0, deletions: 0, binary: '\0' in head)
    let data = readFile(full)
    if data.len > 0 and '\0' in data:
      return NumStat(additions: 0, deletions: 0, binary: true)
    var lines = data.count('\n')
    if data.len > 0 and not data.endsWith("\n"):
      inc lines
    result = NumStat(additions: lines, deletions: 0)
  except CatchableError:
    result = NumStat(additions: 0, deletions: 0)

proc unresolvedConflict*(repoPath, path: string): bool =
  ## `git ls-files -u -- <path>` is non-empty while stages 1/2/3 exist.
  let res = runGit(repoPath, ["ls-files", "-u", "--", path])
  res.code == 0 and res.output.strip().len > 0

proc normalizeStatus*(ch: string): string =
  case ch
  of "A": "A"
  of "D": "D"
  of "R": "R"
  of "C": "C"
  of "U": "U"
  of "T": "M"          # type change shows as modified
  else: "M"

proc statusEntriesCli*(repoPath: string): seq[FileEntry] =
  ## One entry per (file, group). A file with both staged and unstaged
  ## changes appears twice, matching the two sections in the changes tab.
  let res = runGit(repoPath, ["status", "--porcelain=v2", "-z",
                              "--untracked-files=all"])
  if res.code != 0:
    return @[]
  let records = res.output.split('\0')
  # First determine which stats queries are actually needed. Clean repos and
  # untracked-only worktrees then avoid spawning one or two extra `git diff`s.
  var needStaged = false
  var needUnstaged = false
  var scanIdx = 0
  while scanIdx < records.len:
    let rec = records[scanIdx]
    inc scanIdx
    if rec.len < 4:
      continue
    if rec[0] == '1' or rec[0] == '2':
      let x = rec[2]
      let y = rec[3]
      if x != '.' and x != ' ':
        needStaged = true
      if y != '.' and y != ' ':
        needUnstaged = true
      if rec[0] == '2':
        inc scanIdx
  var stagedMap: Table[string, NumStat]
  var unstagedMap: Table[string, NumStat]
  if needStaged:
    let s = runGit(repoPath, ["diff", "--cached", "--numstat", "-z", "-M"])
    for (path, _, stat) in parseNumStat(s.output):
      stagedMap[path] = stat
  if needUnstaged:
    let s = runGit(repoPath, ["diff", "--numstat", "-z", "-M"])
    for (path, _, stat) in parseNumStat(s.output):
      unstagedMap[path] = stat

  var i = 0
  while i < records.len:
    let rec = records[i]
    inc i
    if rec.len == 0:
      continue
    if rec[0] == '#' or rec[0] == '!':
      continue
    if rec[0] == '?':
      let path = rec[2 .. ^1]
      let count = readUntrackedCount(repoPath, path)
      var entry = FileEntry(path: path, status: "A", group: "unstaged",
                            additions: count.additions,
                            deletions: 0, untracked: true,
                            binary: count.binary)
      result.add entry
      continue
    if rec[0] == 'u':
      # "u <XY> <sub> <m1> <m2> <m3> <mW> <h1> <h2> <h3> <path>"
      # Porcelain v2 only emits `u` records for unmerged (unresolved) paths.
      let fields = rec.split(' ', maxsplit = 10)
      if fields.len >= 11:
        let path = fields[10]
        result.add FileEntry(path: path, status: "U", group: "unstaged",
                             conflict: true)
      continue
    if rec[0] in {'1', '2'}:
      let fields = rec.split(' ', maxsplit = (if rec[0] == '2': 9 else: 8))
      if fields.len < (if rec[0] == '2': 10 else: 9):
        continue
      let xy = fields[1]
      var path = fields[fields.len - 1]
      var oldPath = ""
      if rec[0] == '2':
        # For -z, the original path follows as the next record.
        if i < records.len:
          oldPath = records[i]
        inc i
      let x = if xy.len > 0: $xy[0] else: "."
      let y = if xy.len > 1: $xy[1] else: "."
      if x != "." and x != " ":
        var entry = FileEntry(path: path, oldPath: oldPath,
                              status: normalizeStatus(x), group: "staged")
        if stagedMap.hasKey(path):
          entry.additions = stagedMap[path].additions
          entry.deletions = stagedMap[path].deletions
          entry.binary = stagedMap[path].binary
        result.add entry
      if y != "." and y != " ":
        var entry = FileEntry(path: path, oldPath: oldPath,
                              status: normalizeStatus(y), group: "unstaged")
        if unstagedMap.hasKey(path):
          entry.additions = unstagedMap[path].additions
          entry.deletions = unstagedMap[path].deletions
          entry.binary = unstagedMap[path].binary
        result.add entry
      continue
  # Stable order: staged first, then path.
  result.sort(proc(a, b: FileEntry): int =
    let ga = if a.group == "staged": 0 else: 1
    let gb = if b.group == "staged": 0 else: 1
    if ga != gb: cmp(ga, gb) else: cmp(a.path, b.path))

proc statusEntries*(repoPath: string): seq[FileEntry] =
  when defined(knitLibgit2):
    statusEntriesLib(repoPath)
  else:
    statusEntriesCli(repoPath)

proc parentsOf*(repoPath, hash: string): seq[string] =
  let native = parentsOfNative(repoPath, hash)
  if native.ok:
    return native.parents
  let res = runGit(repoPath, ["rev-list", "--parents", "-n", "1", hash])
  if res.code != 0:
    return @[]
  let parts = res.output.strip().splitWhitespace()
  for i in 1 ..< parts.len:
    result.add parts[i]

proc parseNameStatusZ(raw: string): seq[tuple[path, oldPath, status: string]] =
  ## `git show --name-status -z`: `M\0path\0`, `R100\0old\0new\0`.
  var parts = raw.split('\0')
  var i = 0
  while i < parts.len:
    let status = parts[i]
    inc i
    if status.len == 0 or i >= parts.len:
      continue
    let code = status[0]
    let letter = normalizeStatus($code)
    if code == 'R' or code == 'C':
      if i + 1 >= parts.len:
        break
      let oldPath = parts[i]
      let newPath = parts[i + 1]
      i += 2
      result.add (newPath, oldPath, letter)
    else:
      let path = parts[i]
      inc i
      result.add (path, "", letter)

proc commitFilesCli*(repoPath, hash: string): seq[FileEntry] =
  ## Files changed by a commit. For merges this is the first-parent diff,
  ## which is what IDEA/Fork show in the details pane.
  let parents = parentsOf(repoPath, hash)
  var baseArgs: seq[string]
  if parents.len > 1:
    baseArgs = @["diff-tree", "--no-commit-id", "-r", "-M"]
  else:
    baseArgs = @["diff-tree", "--root", "--no-commit-id", "-r", "-M"]
  var nameArgs = baseArgs & @["--name-status", "-z"]
  var numArgs = baseArgs & @["--numstat", "-z"]
  if parents.len > 1:
    nameArgs.add parents[0]
    nameArgs.add hash
    numArgs.add parents[0]
    numArgs.add hash
  else:
    nameArgs.add hash
    numArgs.add hash
  let nameRes = runGit(repoPath, nameArgs)
  if nameRes.code != 0:
    return @[]
  var entries = nameRes.output.parseNameStatusZ()
  let numRes = runGit(repoPath, numArgs)
  var stats: Table[string, NumStat]
  if numRes.code == 0:
    for (path, _, stat) in numRes.output.parseNumStat():
      stats[path] = stat
  for (path, oldPath, letter) in entries:
    var entry = FileEntry(path: path, oldPath: oldPath, status: letter,
                          group: "commit")
    if stats.hasKey(path):
      entry.additions = stats[path].additions
      entry.deletions = stats[path].deletions
      entry.binary = stats[path].binary
    result.add entry

proc commitFiles*(repoPath, hash: string): seq[FileEntry] =
  let native = commitFilesNative(repoPath, hash)
  if native.ok:
    return native.files
  when defined(knitLibgit2):
    commitFilesLib(repoPath, hash)
  else:
    commitFilesCli(repoPath, hash)

proc refsOf*(repoPath: string): seq[tuple[name, typ, target: string]] =
  let native = refsOfNativeRepo(repoPath)
  if native.ok:
    return native.refs
  when defined(knitLibgit2):
    refsOfLib(repoPath)
  else:
    let res = runGit(repoPath, ["for-each-ref",
      "--format=%(refname)%1f%(objectname)"])
    if res.code != 0:
      return @[]
    for line in res.output.splitLines():
      let parts = line.split('\x1f')
      if parts.len != 2:
        continue
      let name = parts[0]
      var typ = "branch"
      var display = name
      if name.startsWith("refs/heads/"):
        display = name["refs/heads/".len .. ^1]
      elif name.startsWith("refs/remotes/"):
        typ = "remote"
        display = name["refs/remotes/".len .. ^1]
      elif name.startsWith("refs/tags/"):
        typ = "tag"
        display = name["refs/tags/".len .. ^1]
      else:
        continue
      result.add (display, typ, parts[1])

proc blameOfCli*(repoPath, filePath: string, hash = "",
                 minLine = 0, maxLine = 0): seq[BlameLine] =
  var args = @["blame", "--line-porcelain", "-M", "-C"]
  if minLine > 0 and maxLine >= minLine:
    args.add "-L"
    args.add($minLine & "," & $maxLine)
  if hash.len > 0:
    args.add hash
  args.add "--"
  args.add filePath
  let res = runGit(repoPath, args, timeoutMs = 30_000)
  if res.code != 0:
    return @[]
  var curHash = ""
  var curAuthor = ""
  var curTime = 0'i64
  var curSummary = ""
  var curLine = 0
  for line in res.output.splitLines():
    if line.len == 0:
      continue
    if line[0] == '\t':
      result.add BlameLine(
        line: curLine,
        hash: curHash,
        shortHash: if curHash.len >= 7: curHash[0 ..< 7] else: curHash,
        author: curAuthor,
        time: curTime,
        summary: curSummary,
        text: line[1 .. ^1],
      )
    elif line.startsWith("author "):
      curAuthor = line["author ".len .. ^1]
    elif line.startsWith("author-time "):
      try:
        curTime = parseInt(line["author-time ".len .. ^1]).int64 * 1000
      except ValueError:
        curTime = 0
    elif line.startsWith("summary "):
      curSummary = line["summary ".len .. ^1]
    else:
      let parts = line.splitWhitespace()
      if parts.len >= 3 and parts[0].len == 40 and
          parts[0].allCharsInSet({'0'..'9', 'a'..'f'}):
        curHash = parts[0]
        try:
          curLine = parseInt(parts[2])
        except ValueError:
          inc curLine

proc blameOf*(repoPath, filePath: string, hash = "",
              minLine = 0, maxLine = 0): seq[BlameLine] =
  when defined(knitLibgit2):
    blameOfLib(repoPath, filePath, hash, minLine, maxLine)
  else:
    blameOfCli(repoPath, filePath, hash, minLine, maxLine)

proc showFileAt*(repoPath, hash, path: string): GitResult =
  runGit(repoPath, ["show", hash & ":" & path], timeoutMs = 30_000)

proc mergeStageContent*(repoPath, path: string, stage: int): GitResult =
  ## stage 1 = base, 2 = ours, 3 = theirs. A missing stage (add/add) is
  ## expected, not a console error.
  runGit(repoPath, ["show", ":" & $stage & ":" & path], timeoutMs = 30_000,
         okCodes = @[0, 128])

proc mergeConflicts*(repoPath: string): seq[string] =
  let res = runGit(repoPath, ["diff", "--name-only", "--diff-filter=U", "-z"])
  if res.code != 0:
    return @[]
  for p in res.output.split('\0'):
    if p.len > 0:
      result.add p

proc compareFiles*(repoPath, baseRev, headRev: string): seq[FileEntry] =
  ## List changed files with +/- stats between two revisions (`baseRev..headRev`).
  if baseRev.strip().len == 0 or headRev.strip().len == 0:
    return @[]
  let statRes = runGit(repoPath, ["diff", "--numstat", "-M", "-z", baseRev, headRev])
  let nameRes = runGit(repoPath, ["diff", "--name-status", "-M", "-z", baseRev, headRev])
  if statRes.code != 0 or nameRes.code != 0:
    return @[]
  var statByPath: Table[string, NumStat]
  for (path, _, st) in parseNumstatZ(statRes.output):
    statByPath[path] = st
  let tokens = nameRes.output.split('\0')
  var i = 0
  while i < tokens.len:
    let raw = tokens[i]
    inc i
    if raw.len == 0:
      continue
    let code = normalizeStatus($raw[0])
    var oldPath = ""
    var path = ""
    if code in ["R", "C"]:
      if i + 1 >= tokens.len:
        break
      oldPath = tokens[i]
      path = tokens[i + 1]
      i += 2
    else:
      if i >= tokens.len:
        break
      path = tokens[i]
      inc i
    var entry = FileEntry(path: path, oldPath: oldPath, status: code, group: "commit")
    if statByPath.hasKey(path):
      entry.additions = statByPath[path].additions
      entry.deletions = statByPath[path].deletions
      entry.binary = statByPath[path].binary
    result.add entry

proc reflogOf*(repoPath: string, limit = 80): seq[ReflogEntry] =
  ## Read recent HEAD reflog entries for safe Undo / recovery.
  let n = max(1, min(300, limit))
  let res = runGit(repoPath, [
    "-c", "i18n.logOutputEncoding=UTF-8",
    "reflog", "-z", "-n", $n,
    "--format=%H%x1f%h%x1f%gd%x1f%gs%x1f%ct",
  ], okCodes = @[0, 128])
  if res.code != 0:
    return @[]
  for rec in res.output.split('\0'):
    if rec.len == 0:
      continue
    let f = rec.split('\x1f')
    if f.len < 5:
      continue
    var ts: int64 = 0
    try:
      ts = parseBiggestInt(f[4].strip()) * 1000
    except ValueError:
      ts = 0
    result.add ReflogEntry(
      hash: f[0].strip(),
      shortHash: f[1].strip(),
      selector: f[2].strip(),
      action: f[3].strip(),
      epochMs: ts,
    )
