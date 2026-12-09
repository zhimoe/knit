## In-process libgit2 status, refs, revwalk log, and commit file readers.

when defined(knitLibgit2):
  import std/[algorithm, os, strutils, tables]
  import ../types
  import ./ffi

  # --- status --------------------------------------------------------------

  proc statusOfLib*(repoPath: string): Repo =
    ## In-process repository status via libgit2 (docs/04 §3.2).
    result.path = normalizePath(repoPath)
    result.name = repoPath.lastPathPart
    result.id = repoId(repoPath)
    result.lang = detectRepoLang(repoPath)
    let wtMeta = detectWorktreeMeta(repoPath)
    result.worktreeOf = wtMeta.worktreeOf
    result.handId = wtMeta.handId
    result.ahead = -1
    result.behind = -1

    let opened = openRepo(repoPath)
    if opened.repo == nil:
      result.error = opened.err
      return
    let repo = opened.repo
    defer: git_repository_free(repo)

    let detached = git_repository_head_detached(repo) == 1
    let unborn = git_repository_head_unborn(repo) == 1
    result.detached = detached

    if unborn:
      var rawHead: GitReference = nil
      if git_reference_lookup(addr rawHead, repo, "HEAD") == 0 and rawHead != nil:
        defer: git_reference_free(rawHead)
        let target = safeStr(git_reference_symbolic_target(rawHead))
        if target.startsWith("refs/heads/"):
          result.branch = target["refs/heads/".len .. ^1]
    else:
      var headRef: GitReference = nil
      if git_repository_head(addr headRef, repo) == 0 and headRef != nil:
        defer: git_reference_free(headRef)
        let oid = git_reference_target(headRef)
        if oid != nil:
          let fullHex = oidHex(oid)
          result.head = if fullHex.len >= 7: fullHex[0 ..< 7] else: fullHex
          var commit: GitCommit = nil
          if git_commit_lookup(addr commit, repo, oid) == 0 and commit != nil:
            result.lastCommitAt = git_commit_time(commit) * 1000
            git_commit_free(commit)
        if not detached:
          result.branch = safeStr(git_reference_shorthand(headRef))
          var upRef: GitReference = nil
          if git_branch_upstream(addr upRef, headRef) == 0 and upRef != nil:
            defer: git_reference_free(upRef)
            let upOid = git_reference_target(upRef)
            if oid != nil and upOid != nil:
              var ahead, behind: csize_t = 0
              if git_graph_ahead_behind(addr ahead, addr behind, repo,
                                        oid, upOid) == 0:
                result.ahead = ahead.int
                result.behind = behind.int

    var opts: GitStatusOptions
    discard git_status_options_init(addr opts, GIT_STATUS_OPTIONS_VERSION)
    opts.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR
    opts.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED or
                 GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS or
                 GIT_STATUS_OPT_RENAMES_HEAD_TO_INDEX

    var list: GitStatusList = nil
    if git_status_list_new(addr list, repo, addr opts) != 0 or list == nil:
      result.error = lastGitErr()
      return
    defer: git_status_list_free(list)

    let count = git_status_list_entrycount(list)
    for idx in 0'u ..< count:
      let entry = git_status_byindex(list, idx)
      if entry == nil:
        continue
      let st = entry.status
      if (st and GIT_STATUS_CONFLICTED) != 0:
        inc result.dirty.conflicted
        continue
      if (st and (GIT_STATUS_INDEX_NEW or GIT_STATUS_INDEX_MODIFIED or
                  GIT_STATUS_INDEX_DELETED or GIT_STATUS_INDEX_RENAMED or
                  GIT_STATUS_INDEX_TYPECHANGE)) != 0:
        inc result.dirty.staged
      if (st and (GIT_STATUS_WT_MODIFIED or GIT_STATUS_WT_DELETED or
                  GIT_STATUS_WT_TYPECHANGE or GIT_STATUS_WT_RENAMED)) != 0:
        inc result.dirty.unstaged
      if (st and GIT_STATUS_WT_NEW) != 0:
        inc result.dirty.untracked

  # --- statusEntries -------------------------------------------------------

  type LineStats = tuple[additions, deletions: int, binary: bool]

  proc collectDiffStats(diff: GitDiff): Table[string, LineStats] =
    if diff == nil:
      return
    let n = git_diff_num_deltas(diff)
    for i in 0'u ..< n:
      let delta = git_diff_get_delta(diff, i)
      if delta == nil:
        continue
      let p = safeStr(delta.new_file.path)
      let key = if p.len > 0: p else: safeStr(delta.old_file.path)
      if (delta.flags and GIT_DIFF_FLAG_BINARY) != 0:
        result[key] = (0, 0, true)
        continue
      var patch: GitPatch = nil
      if git_patch_from_diff(addr patch, diff, i) == 0 and patch != nil:
        defer: git_patch_free(patch)
        let pDelta = git_patch_get_delta(patch)
        if pDelta != nil and (pDelta.flags and GIT_DIFF_FLAG_BINARY) != 0:
          result[key] = (0, 0, true)
        else:
          var ctx, adds, dels: csize_t = 0
          discard git_patch_line_stats(addr ctx, addr adds, addr dels, patch)
          result[key] = (adds.int, dels.int, false)

  proc countUntrackedFile(repoPath, relPath: string): LineStats =
    const MaxCountBytes = 2 * 1024 * 1024
    let full = repoPath / relPath
    if not fileExists(full):
      return (0, 0, false)
    try:
      let sz = getFileSize(full)
      if sz > MaxCountBytes:
        let f = open(full, fmRead)
        defer: f.close()
        var head = newString(min(8192, sz.int))
        let n = f.readChars(head)
        head.setLen(n)
        return (0, 0, '\0' in head)
      let data = readFile(full)
      if data.len > 0 and '\0' in data:
        return (0, 0, true)
      var lines = data.count('\n')
      if data.len > 0 and not data.endsWith("\n"):
        inc lines
      (lines, 0, false)
    except CatchableError:
      (0, 0, false)

  proc statusEntriesLib*(repoPath: string): seq[FileEntry] =
    ## Detailed staged/unstaged/untracked/conflicted entries with +/- stats.
    let opened = openRepo(repoPath)
    if opened.repo == nil:
      return @[]
    let repo = opened.repo
    defer: git_repository_free(repo)

    var opts: GitStatusOptions
    discard git_status_options_init(addr opts, GIT_STATUS_OPTIONS_VERSION)
    opts.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR
    opts.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED or
                 GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS or
                 GIT_STATUS_OPT_RENAMES_HEAD_TO_INDEX

    var list: GitStatusList = nil
    if git_status_list_new(addr list, repo, addr opts) != 0 or list == nil:
      return @[]
    defer: git_status_list_free(list)

    # Staged & unstaged numstat via in-process libgit2 diffs.
    var stagedMap: Table[string, LineStats]
    var unstagedMap: Table[string, LineStats]
    var diffOpts: GitDiffOptions
    discard git_diff_options_init(addr diffOpts, GIT_DIFF_OPTIONS_VERSION)
    var findOpts: GitDiffFindOptions
    discard git_diff_find_options_init(addr findOpts, GIT_DIFF_FIND_OPTIONS_VERSION)
    findOpts.flags = GIT_DIFF_FIND_RENAMES

    let headTree = headTreeOf(repo)
    defer:
      if headTree != nil: git_tree_free(headTree)
    var stagedDiff: GitDiff = nil
    if git_diff_tree_to_index(addr stagedDiff, repo, headTree, nil, addr diffOpts) == 0 and
        stagedDiff != nil:
      defer: git_diff_free(stagedDiff)
      discard git_diff_find_similar(stagedDiff, addr findOpts)
      stagedMap = collectDiffStats(stagedDiff)

    var unstagedDiff: GitDiff = nil
    if git_diff_index_to_workdir(addr unstagedDiff, repo, nil, addr diffOpts) == 0 and
        unstagedDiff != nil:
      defer: git_diff_free(unstagedDiff)
      discard git_diff_find_similar(unstagedDiff, addr findOpts)
      unstagedMap = collectDiffStats(unstagedDiff)

    let count = git_status_list_entrycount(list)
    for idx in 0'u ..< count:
      let entry = git_status_byindex(list, idx)
      if entry == nil:
        continue
      let st = entry.status
      if (st and GIT_STATUS_CONFLICTED) != 0:
        let delta = if entry.index_to_workdir != nil: entry.index_to_workdir
                    else: entry.head_to_index
        if delta != nil:
          let p = safeStr(delta.new_file.path)
          let path = if p.len > 0: p else: safeStr(delta.old_file.path)
          result.add FileEntry(path: path, status: "U", group: "unstaged",
                               conflict: true)
        continue

      if (st and GIT_STATUS_WT_NEW) != 0 and entry.index_to_workdir != nil:
        let path = safeStr(entry.index_to_workdir.new_file.path)
        let stats = countUntrackedFile(repoPath, path)
        result.add FileEntry(path: path, status: "A", group: "unstaged",
                             additions: stats.additions, deletions: 0,
                             binary: stats.binary, untracked: true)
        if (st and (GIT_STATUS_INDEX_NEW or GIT_STATUS_INDEX_MODIFIED or
                    GIT_STATUS_INDEX_DELETED or GIT_STATUS_INDEX_RENAMED or
                    GIT_STATUS_INDEX_TYPECHANGE)) == 0:
          continue

      if (st and (GIT_STATUS_INDEX_NEW or GIT_STATUS_INDEX_MODIFIED or
                  GIT_STATUS_INDEX_DELETED or GIT_STATUS_INDEX_RENAMED or
                  GIT_STATUS_INDEX_TYPECHANGE)) != 0 and entry.head_to_index != nil:
        let d = entry.head_to_index
        let path = if safeStr(d.new_file.path).len > 0: safeStr(d.new_file.path)
                   else: safeStr(d.old_file.path)
        let oldPath = if d.status == GIT_DELTA_RENAMED or d.status == GIT_DELTA_COPIED:
                        safeStr(d.old_file.path)
                      else: ""
        var fe = FileEntry(path: path, oldPath: oldPath,
                           status: deltaStatusChar(d.status), group: "staged")
        if stagedMap.hasKey(path):
          fe.additions = stagedMap[path].additions
          fe.deletions = stagedMap[path].deletions
          fe.binary = stagedMap[path].binary
        result.add fe

      if (st and (GIT_STATUS_WT_MODIFIED or GIT_STATUS_WT_DELETED or
                  GIT_STATUS_WT_TYPECHANGE or GIT_STATUS_WT_RENAMED)) != 0 and
          entry.index_to_workdir != nil:
        let d = entry.index_to_workdir
        let path = if safeStr(d.new_file.path).len > 0: safeStr(d.new_file.path)
                   else: safeStr(d.old_file.path)
        let oldPath = if d.status == GIT_DELTA_RENAMED or d.status == GIT_DELTA_COPIED:
                        safeStr(d.old_file.path)
                      else: ""
        var fe = FileEntry(path: path, oldPath: oldPath,
                           status: deltaStatusChar(d.status), group: "unstaged")
        if unstagedMap.hasKey(path):
          fe.additions = unstagedMap[path].additions
          fe.deletions = unstagedMap[path].deletions
          fe.binary = unstagedMap[path].binary
        result.add fe

    result.sort(proc(a, b: FileEntry): int =
      let ga = if a.group == "staged": 0 else: 1
      let gb = if b.group == "staged": 0 else: 1
      if ga != gb: cmp(ga, gb) else: cmp(a.path, b.path))

  # --- refs ----------------------------------------------------------------

  proc refsOfLib*(repoPath: string): seq[tuple[name, typ, target: string]] =
    ## List local branches, remotes and tags in-process.
    let opened = openRepo(repoPath)
    if opened.repo == nil:
      return @[]
    let repo = opened.repo
    defer: git_repository_free(repo)

    var iter: GitReferenceIterator = nil
    if git_reference_iterator_new(addr iter, repo) != 0 or iter == nil:
      return @[]
    defer: git_reference_iterator_free(iter)

    var refObj: GitReference = nil
    while git_reference_next(addr refObj, iter) == 0:
      if refObj == nil:
        continue
      let fullName = safeStr(git_reference_name(refObj))
      var resolved: GitReference = nil
      var targetHex = ""
      if git_reference_resolve(addr resolved, refObj) == 0 and resolved != nil:
        let oid = git_reference_target(resolved)
        targetHex = oidHex(oid)
        git_reference_free(resolved)
      git_reference_free(refObj)
      refObj = nil

      var typ = ""
      var display = fullName
      if fullName.startsWith("refs/heads/"):
        typ = "branch"
        display = fullName["refs/heads/".len .. ^1]
      elif fullName.startsWith("refs/remotes/"):
        typ = "remote"
        display = fullName["refs/remotes/".len .. ^1]
      elif fullName.startsWith("refs/tags/"):
        typ = "tag"
        display = fullName["refs/tags/".len .. ^1]
      else:
        continue
      result.add (display, typ, targetHex)

  # --- log / revwalk -------------------------------------------------------

  proc buildRefLookup(repo: GitRepository): Table[string, seq[string]] =
    var iter: GitReferenceIterator = nil
    if git_reference_iterator_new(addr iter, repo) != 0 or iter == nil:
      return
    defer: git_reference_iterator_free(iter)
    var refObj: GitReference = nil
    while git_reference_next(addr refObj, iter) == 0:
      if refObj == nil:
        continue
      let fullName = safeStr(git_reference_name(refObj))
      var targetHex = ""
      var peeled: GitObject = nil
      if git_reference_peel(addr peeled, refObj, GIT_OBJECT_COMMIT) == 0 and peeled != nil:
        targetHex = oidHex(git_object_id(peeled))
        git_object_free(peeled)
      else:
        var resolved: GitReference = nil
        if git_reference_resolve(addr resolved, refObj) == 0 and resolved != nil:
          targetHex = oidHex(git_reference_target(resolved))
          git_reference_free(resolved)
      git_reference_free(refObj)
      refObj = nil
      if targetHex.len == 0:
        continue
      var display = ""
      if fullName.startsWith("refs/heads/"):
        display = fullName["refs/heads/".len .. ^1]
      elif fullName.startsWith("refs/remotes/"):
        display = fullName["refs/remotes/".len .. ^1]
      elif fullName.startsWith("refs/tags/"):
        display = "tag: " & fullName["refs/tags/".len .. ^1]
      else:
        continue
      result.mgetOrPut(targetHex, @[]).add display

  proc rankRef(name: string): int =
    if name.startsWith("HEAD"): 0
    elif name.startsWith("tag:"): 2
    elif '/' in name: 1
    else: 3

  proc logOfLib*(repoPath: string, limit: int, branch = "",
                 allBranches = false, cursor = ""): tuple[commits: seq[Commit],
                 hasMore: bool, nextCursor: string] =
    ## In-process revwalk with topological+time ordering and cursor pagination.
    let opened = openRepo(repoPath)
    if opened.repo == nil:
      return
    let repo = opened.repo
    defer: git_repository_free(repo)

    var walk: GitRevwalk = nil
    if git_revwalk_new(addr walk, repo) != 0 or walk == nil:
      return
    defer: git_revwalk_free(walk)

    discard git_revwalk_sorting(walk, GIT_SORT_TOPOLOGICAL or GIT_SORT_TIME)

    var pushed = false
    if allBranches:
      var iter: GitReferenceIterator = nil
      if git_reference_iterator_new(addr iter, repo) == 0 and iter != nil:
        defer: git_reference_iterator_free(iter)
        var refObj: GitReference = nil
        while git_reference_next(addr refObj, iter) == 0:
          if refObj == nil:
            continue
          var peeled: GitObject = nil
          if git_reference_peel(addr peeled, refObj, GIT_OBJECT_COMMIT) == 0 and peeled != nil:
            if git_revwalk_push(walk, git_object_id(peeled)) == 0:
              pushed = true
            git_object_free(peeled)
          git_reference_free(refObj)
          refObj = nil
    elif branch.len > 0:
      var obj: GitObject = nil
      if git_revparse_single(addr obj, repo, branch.cstring) == 0 and obj != nil:
        defer: git_object_free(obj)
        var peeled: GitObject = nil
        if git_object_peel(addr peeled, obj, GIT_OBJECT_COMMIT) == 0 and peeled != nil:
          defer: git_object_free(peeled)
          if git_revwalk_push(walk, git_object_id(peeled)) == 0:
            pushed = true
    else:
      if git_revwalk_push_head(walk) == 0:
        pushed = true

    if not pushed:
      return

    let refLookup = buildRefLookup(repo)
    var headHex = ""
    var headName = ""
    if git_repository_head_unborn(repo) != 1:
      var headRef: GitReference = nil
      if git_repository_head(addr headRef, repo) == 0 and headRef != nil:
        defer: git_reference_free(headRef)
        headHex = oidHex(git_reference_target(headRef))
        if git_repository_head_detached(repo) == 1:
          headName = "HEAD"
        else:
          let shortName = safeStr(git_reference_shorthand(headRef))
          headName = if shortName.len > 0: "HEAD -> " & shortName else: "HEAD"

    var skipping = cursor.len > 0
    var oid: GitOid
    let targetLimit = max(1, limit)
    while git_revwalk_next(addr oid, walk) == 0:
      let hex = oidHex(addr oid)
      if skipping:
        if hex == cursor or hex.startsWith(cursor):
          skipping = false
        continue
      if result.commits.len >= targetLimit:
        result.hasMore = true
        break

      var commit: GitCommit = nil
      if git_commit_lookup(addr commit, repo, addr oid) != 0 or commit == nil:
        continue
      var c = Commit(
        hash: hex,
        shortHash: if hex.len >= 7: hex[0 ..< 7] else: hex,
      )
      let pcount = git_commit_parentcount(commit)
      for pIdx in 0'u32 ..< pcount:
        let pid = git_commit_parent_id(commit, pIdx)
        if pid != nil:
          c.parents.add oidHex(pid)

      let author = git_commit_author(commit)
      if author != nil:
        c.authorName = sanitizeUtf8(safeStr(author.name))
        c.authorEmail = sanitizeUtf8(safeStr(author.email))
        c.committedAt = author.`when`.time * 1000
      else:
        c.committedAt = git_commit_time(commit) * 1000

      let rawMsg = sanitizeUtf8(safeStr(git_commit_message(commit)))
      let nl = rawMsg.find('\n')
      if nl >= 0:
        c.subject = rawMsg[0 ..< nl].strip(leading = false, trailing = true, chars = {'\r'})
        c.body = rawMsg[nl + 1 .. ^1].strip()
      else:
        c.subject = rawMsg.strip(leading = false, trailing = true, chars = {'\r'})
        c.body = ""
      if c.subject.len > 300:
        c.subject = c.subject[0 ..< 300] & "…"
      if c.body.len > 600:
        c.body = c.body[0 ..< 600] & "…"

      if refLookup.hasKey(hex):
        c.refs = refLookup[hex]
      if headHex.len > 0 and hex == headHex and headName.len > 0:
        if headName notin c.refs:
          c.refs.insert(headName, 0)
        if headName.startsWith("HEAD -> "):
          let bName = headName["HEAD -> ".len .. ^1]
          var kept: seq[string]
          for r in c.refs:
            if r != bName:
              kept.add r
          c.refs = kept
      if c.refs.len > 1:
        c.refs.sort(proc(a, b: string): int = cmp(rankRef(a), rankRef(b)))

      git_commit_free(commit)
      result.commits.add c

    if result.hasMore and result.commits.len > 0:
      result.nextCursor = result.commits[^1].hash

  # --- commitFiles ---------------------------------------------------------

  proc commitFilesLib*(repoPath, hash: string): seq[FileEntry] =
    ## Files changed by a commit (first-parent diff for merge commits).
    let opened = openRepo(repoPath)
    if opened.repo == nil:
      return @[]
    let repo = opened.repo
    defer: git_repository_free(repo)

    var obj: GitObject = nil
    if git_revparse_single(addr obj, repo, hash.cstring) != 0 or obj == nil:
      return @[]
    defer: git_object_free(obj)
    var peeled: GitObject = nil
    if git_object_peel(addr peeled, obj, GIT_OBJECT_COMMIT) != 0 or peeled == nil:
      return @[]
    let commit = cast[GitCommit](peeled)
    defer: git_commit_free(commit)

    var newTree: GitTree = nil
    if git_commit_tree(addr newTree, commit) != 0 or newTree == nil:
      return @[]
    defer: git_tree_free(newTree)

    var oldTree: GitTree = nil
    if git_commit_parentcount(commit) > 0:
      var parent: GitCommit = nil
      if git_commit_parent(addr parent, commit, 0) == 0 and parent != nil:
        discard git_commit_tree(addr oldTree, parent)
        git_commit_free(parent)
    defer:
      if oldTree != nil: git_tree_free(oldTree)

    var opts: GitDiffOptions
    discard git_diff_options_init(addr opts, GIT_DIFF_OPTIONS_VERSION)
    var diff: GitDiff = nil
    if git_diff_tree_to_tree(addr diff, repo, oldTree, newTree, addr opts) != 0 or diff == nil:
      return @[]
    defer: git_diff_free(diff)

    var findOpts: GitDiffFindOptions
    discard git_diff_find_options_init(addr findOpts, GIT_DIFF_FIND_OPTIONS_VERSION)
    findOpts.flags = GIT_DIFF_FIND_RENAMES
    discard git_diff_find_similar(diff, addr findOpts)

    let stats = collectDiffStats(diff)
    let n = git_diff_num_deltas(diff)
    for i in 0'u ..< n:
      let d = git_diff_get_delta(diff, i)
      if d == nil:
        continue
      let path = if safeStr(d.new_file.path).len > 0: safeStr(d.new_file.path)
                 else: safeStr(d.old_file.path)
      let oldPath = if d.status == GIT_DELTA_RENAMED or d.status == GIT_DELTA_COPIED:
                      safeStr(d.old_file.path)
                    else: ""
      var fe = FileEntry(path: path, oldPath: oldPath,
                         status: deltaStatusChar(d.status), group: "commit")
      if stats.hasKey(path):
        fe.additions = stats[path].additions
        fe.deletions = stats[path].deletions
        fe.binary = stats[path].binary
      elif (d.flags and GIT_DIFF_FLAG_BINARY) != 0:
        fe.binary = true
      result.add fe
