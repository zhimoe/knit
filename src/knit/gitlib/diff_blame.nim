## In-process libgit2 commit/workdir diff, blame, and worktree readers.

when defined(knitLibgit2):
  import std/[os, strutils, tables]
  import ../types
  import ./ffi

  # --- diff ----------------------------------------------------------------

  proc patchToDiffFile(patch: GitPatch, fallbackPath: string): DiffFile =
    result = DiffFile(size: -1, path: fallbackPath, oldPath: fallbackPath, status: "M")
    let delta = git_patch_get_delta(patch)
    if delta != nil:
      let np = safeStr(delta.new_file.path)
      let op = safeStr(delta.old_file.path)
      result.path = if np.len > 0: np else: (if op.len > 0: op else: fallbackPath)
      result.oldPath = if op.len > 0: op else: result.path
      result.status = deltaStatusChar(delta.status)
      if (delta.flags and GIT_DIFF_FLAG_BINARY) != 0:
        result.binary = true
        result.size = int64(max(delta.new_file.size, delta.old_file.size))
        return
    let nHunks = git_patch_num_hunks(patch)
    for hi in 0'u ..< nHunks:
      var hunkPtr: ptr GitDiffHunk = nil
      var lineCount: csize_t = 0
      if git_patch_get_hunk(cast[pointer](addr hunkPtr), addr lineCount, patch, hi) != 0 or hunkPtr == nil:
        continue
      var headerStr = newString(hunkPtr.header_len.int)
      if hunkPtr.header_len > 0:
        copyMem(addr headerStr[0], addr hunkPtr.header[0], hunkPtr.header_len.int)
      headerStr = sanitizeUtf8(stripTrailingNewline(headerStr))
      var h = Hunk(
        header: headerStr,
        oldStart: hunkPtr.old_start.int,
        oldLines: hunkPtr.old_lines.int,
        newStart: hunkPtr.new_start.int,
        newLines: hunkPtr.new_lines.int,
      )
      for li in 0'u ..< lineCount:
        var linePtr: ptr GitDiffLine = nil
        if git_patch_get_line_in_hunk(cast[pointer](addr linePtr), patch, hi, li) != 0 or linePtr == nil:
          continue
        let origin = linePtr.origin
        if origin in {'>', '<', '='}:
          # EOFNL marker for the line immediately above.
          if h.rows.len > 0:
            h.rows[^1].noEol = true
          continue
        if origin notin {' ', '+', '-'}:
          continue
        var text = newString(linePtr.content_len.int)
        if linePtr.content_len > 0 and linePtr.content != nil:
          copyMem(addr text[0], linePtr.content, linePtr.content_len.int)
        let hadLf = text.len > 0 and text[^1] == '\n'
        let hadCr = hadLf and text.len > 1 and text[^2] == '\r'
        text = sanitizeUtf8(stripTrailingNewline(text))
        var row = DiffRow(
          t: (if origin == '+': "add" elif origin == '-': "del" else: "ctx"),
          oldNo: (if linePtr.old_lineno > 0: linePtr.old_lineno.int else: 0),
          newNo: (if linePtr.new_lineno > 0: linePtr.new_lineno.int else: 0),
          text: text,
          cr: hadCr,
          noEol: not hadLf,
        )
        if origin == '+':
          inc result.additions
        elif origin == '-':
          inc result.deletions
        h.rows.add row
      result.hunks.add h

  proc treeHasPath(tree: GitTree, path: string): bool =
    if tree == nil or path.len == 0:
      return false
    var entry: GitTreeEntry = nil
    if git_tree_entry_bypath(addr entry, tree, path.cstring) != 0 or entry == nil:
      return false
    defer: git_tree_entry_free(entry)
    true

  proc diffOfCommitLib*(repoPath, hash, filePath: string,
                        ignoreWhitespace = false,
                        contextLines = 3): DiffFile =
    ## In-process commit diff for one file (caller applies word highlights).
    result = DiffFile(size: -1, path: filePath, oldPath: filePath, status: "M")
    let opened = openRepo(repoPath)
    if opened.repo == nil:
      return
    let repo = opened.repo
    defer: git_repository_free(repo)

    var obj: GitObject = nil
    if git_revparse_single(addr obj, repo, hash.cstring) != 0 or obj == nil:
      return
    defer: git_object_free(obj)
    var peeled: GitObject = nil
    if git_object_peel(addr peeled, obj, GIT_OBJECT_COMMIT) != 0 or peeled == nil:
      return
    let commit = cast[GitCommit](peeled)
    defer: git_commit_free(commit)

    var newTree: GitTree = nil
    if git_commit_tree(addr newTree, commit) != 0 or newTree == nil:
      return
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
    opts.context_lines = uint32(max(0, contextLines))
    opts.interhunk_lines = 0
    if ignoreWhitespace:
      opts.flags = opts.flags or GIT_DIFF_IGNORE_WHITESPACE

    # When the path exists on both sides a rename cannot apply to it, so a
    # literal pathspec diff avoids walking the entire tree and running rename
    # similarity scoring over every changed file in the commit. Paths missing
    # on either side (adds/deletes/renames) keep the full-tree path.
    let bothExist = filePath.len > 0 and treeHasPath(oldTree, filePath) and
                    treeHasPath(newTree, filePath)
    var pathCstr = filePath.cstring
    var pathArr = [pathCstr]
    if bothExist:
      opts.pathspec.strings = cast[ptr UncheckedArray[cstring]](addr pathArr[0])
      opts.pathspec.count = 1
      opts.flags = opts.flags or GIT_DIFF_DISABLE_PATHSPEC_MATCH

    var diff: GitDiff = nil
    if git_diff_tree_to_tree(addr diff, repo, oldTree, newTree, addr opts) != 0 or diff == nil:
      return
    defer: git_diff_free(diff)

    if not bothExist:
      var findOpts: GitDiffFindOptions
      discard git_diff_find_options_init(addr findOpts, GIT_DIFF_FIND_OPTIONS_VERSION)
      findOpts.flags = GIT_DIFF_FIND_RENAMES
      discard git_diff_find_similar(diff, addr findOpts)

    let n = git_diff_num_deltas(diff)
    for i in 0'u ..< n:
      let d = git_diff_get_delta(diff, i)
      if d == nil:
        continue
      let np = safeStr(d.new_file.path)
      let op = safeStr(d.old_file.path)
      if filePath.len == 0 or np == filePath or op == filePath:
        var patch: GitPatch = nil
        if git_patch_from_diff(addr patch, diff, i) == 0 and patch != nil:
          defer: git_patch_free(patch)
          return patchToDiffFile(patch, filePath)
        break
    if bothExist:
      return result

  proc diffOfUntrackedLib(repoPath, filePath: string): DiffFile =
    const MaxUntrackedDiffBytes = 2 * 1024 * 1024
    result = DiffFile(size: -1, path: filePath, oldPath: filePath, status: "A")
    let full = repoPath / filePath
    if not fileExists(full):
      return
    try:
      let sz = getFileSize(full)
      result.size = sz
      if sz > MaxUntrackedDiffBytes:
        let f = open(full, fmRead)
        defer: f.close()
        var head = newString(min(8192, sz.int))
        let n = f.readChars(head)
        head.setLen(n)
        result.binary = true
        return
      let raw = readFile(full)
      if raw.len > 0 and '\0' in raw:
        result.binary = true
        return
      if raw.len == 0:
        return
      let rawHadLf = raw.endsWith("\n")
      var text = raw
      if rawHadLf:
        text.setLen(text.len - 1)
      let lines = text.split('\n')
      var h = Hunk(
        header: "@@ -0,0 +1," & $lines.len & " @@",
        oldStart: 0, oldLines: 0,
        newStart: 1, newLines: lines.len,
      )
      for idx, rawLine in lines:
        var line = rawLine
        let hadCr = line.len > 0 and line[^1] == '\r'
        if hadCr:
          line.setLen(line.len - 1)
        h.rows.add DiffRow(t: "add", newNo: idx + 1,
                           text: sanitizeUtf8(line), cr: hadCr,
                           noEol: idx == lines.high and not rawHadLf)
      result.additions = lines.len
      result.hunks.add h
    except CatchableError:
      discard

  proc diffOfWorkdirLib*(repoPath, filePath: string, staged, untracked: bool,
                         ignoreWhitespace = false,
                         contextLines = 3): DiffFile =
    ## In-process staged / unstaged / untracked diff for one file.
    if untracked:
      return diffOfUntrackedLib(repoPath, filePath)

    result = DiffFile(size: -1, path: filePath, oldPath: filePath, status: "M")
    let opened = openRepo(repoPath)
    if opened.repo == nil:
      return
    let repo = opened.repo
    defer: git_repository_free(repo)

    var opts: GitDiffOptions
    discard git_diff_options_init(addr opts, GIT_DIFF_OPTIONS_VERSION)
    opts.context_lines = uint32(max(0, contextLines))
    opts.interhunk_lines = 0
    opts.flags = GIT_DIFF_INCLUDE_TYPECHANGE
    if ignoreWhitespace:
      opts.flags = opts.flags or GIT_DIFF_IGNORE_WHITESPACE

    var pathCstr = filePath.cstring
    var pathArr = [pathCstr]
    if filePath.len > 0 and not staged:
      opts.pathspec.strings = cast[ptr UncheckedArray[cstring]](addr pathArr[0])
      opts.pathspec.count = 1
      opts.flags = opts.flags or GIT_DIFF_DISABLE_PATHSPEC_MATCH

    var diff: GitDiff = nil
    if staged:
      let headTree = headTreeOf(repo)
      defer:
        if headTree != nil: git_tree_free(headTree)
      if git_diff_tree_to_index(addr diff, repo, headTree, nil, addr opts) != 0 or diff == nil:
        return
    else:
      if git_diff_index_to_workdir(addr diff, repo, nil, addr opts) != 0 or diff == nil:
        return
    defer: git_diff_free(diff)

    if staged:
      var findOpts: GitDiffFindOptions
      discard git_diff_find_options_init(addr findOpts, GIT_DIFF_FIND_OPTIONS_VERSION)
      findOpts.flags = GIT_DIFF_FIND_RENAMES
      discard git_diff_find_similar(diff, addr findOpts)

    let n = git_diff_num_deltas(diff)
    for i in 0'u ..< n:
      let d = git_diff_get_delta(diff, i)
      if d == nil:
        continue
      let np = safeStr(d.new_file.path)
      let op = safeStr(d.old_file.path)
      if filePath.len == 0 or np == filePath or op == filePath:
        var patch: GitPatch = nil
        if git_patch_from_diff(addr patch, diff, i) == 0 and patch != nil:
          defer: git_patch_free(patch)
          return patchToDiffFile(patch, filePath)
        break

  # --- blame ---------------------------------------------------------------

  proc readFileLinesAt(repo: GitRepository, repoPath, filePath, hash: string): seq[string] =
    var raw = ""
    if hash.len > 0:
      var obj: GitObject = nil
      if git_revparse_single(addr obj, repo, hash.cstring) == 0 and obj != nil:
        defer: git_object_free(obj)
        var peeled: GitObject = nil
        if git_object_peel(addr peeled, obj, GIT_OBJECT_TREE) == 0 and peeled != nil:
          let tree = cast[GitTree](peeled)
          defer: git_tree_free(tree)
          var entry: GitTreeEntry = nil
          if git_tree_entry_bypath(addr entry, tree, filePath.cstring) == 0 and entry != nil:
            defer: git_tree_entry_free(entry)
            var blob: GitBlob = nil
            if git_blob_lookup(addr blob, repo, git_tree_entry_id(entry)) == 0 and blob != nil:
              defer: git_blob_free(blob)
              if git_blob_is_binary(blob) == 0:
                let sz = git_blob_rawsize(blob).int
                let content = git_blob_rawcontent(blob)
                if sz > 0 and content != nil:
                  raw = newString(sz)
                  copyMem(addr raw[0], content, sz)
    else:
      let full = repoPath / filePath
      if fileExists(full):
        try:
          let data = readFile(full)
          if not (data.len > 0 and '\0' in data):
            raw = data
        except CatchableError:
          discard
    if raw.len == 0:
      return @[]
    if raw.endsWith("\n"):
      raw.setLen(raw.len - 1)
    for line in raw.split('\n'):
      var clean = line
      if clean.len > 0 and clean[^1] == '\r':
        clean.setLen(clean.len - 1)
      result.add sanitizeUtf8(clean)

  proc blameOfLib*(repoPath, filePath: string, hash = "",
                   minLine = 0, maxLine = 0): seq[BlameLine] =
    ## In-process blame with intra-file move/copy tracking (-M -C equivalent).
    let opened = openRepo(repoPath)
    if opened.repo == nil:
      return @[]
    let repo = opened.repo
    defer: git_repository_free(repo)

    let textLines = readFileLinesAt(repo, repoPath, filePath,
                                    if hash.len > 0: hash else: "HEAD")
    if textLines.len == 0:
      return @[]
    if minLine > textLines.len:
      return @[]

    var opts: GitBlameOptions
    discard git_blame_options_init(addr opts, GIT_BLAME_OPTIONS_VERSION)
    opts.flags = GIT_BLAME_TRACK_COPIES_SAME_FILE or
                 GIT_BLAME_TRACK_COPIES_SAME_COMMIT_MOVES
    if minLine > 1:
      opts.min_line = minLine.csize_t
    if maxLine > 0 and maxLine < textLines.len:
      opts.max_line = maxLine.csize_t
    if hash.len > 0:
      var obj: GitObject = nil
      if git_revparse_single(addr obj, repo, hash.cstring) == 0 and obj != nil:
        var peeled: GitObject = nil
        if git_object_peel(addr peeled, obj, GIT_OBJECT_COMMIT) == 0 and peeled != nil:
          let oid = git_object_id(peeled)
          if oid != nil:
            opts.newest_commit = oid[]
          git_object_free(peeled)
        git_object_free(obj)

    var blame: GitBlame = nil
    if git_blame_file(addr blame, repo, filePath.cstring, addr opts) != 0 or blame == nil:
      return @[]
    defer: git_blame_free(blame)

    var summaryCache: Table[string, string]
    let hCount = git_blame_get_hunk_count(blame)
    for hi in 0'u32 ..< hCount:
      let hunk = git_blame_get_hunk_byindex(blame, hi)
      if hunk == nil:
        continue
      let hex = oidHex(hunk.final_commit_id)
      let shortHex = if hex.len >= 7: hex[0 ..< 7] else: hex
      let author = if hunk.final_signature != nil:
                     sanitizeUtf8(safeStr(hunk.final_signature.name))
                   else: ""
      let ts = if hunk.final_signature != nil:
                 hunk.final_signature.`when`.time * 1000
               else: 0'i64
      var summary = ""
      if summaryCache.hasKey(hex):
        summary = summaryCache[hex]
      elif hex.len > 0 and hex != "0000000000000000000000000000000000000000":
        var commit: GitCommit = nil
        var cid = hunk.final_commit_id
        if git_commit_lookup(addr commit, repo, addr cid) == 0 and commit != nil:
          summary = sanitizeUtf8(safeStr(git_commit_summary(commit)))
          git_commit_free(commit)
        summaryCache[hex] = summary

      let startLine = hunk.final_start_line_number.int
      let nLines = hunk.lines_in_hunk.int
      for offset in 0 ..< nLines:
        let lineNo = startLine + offset
        let txt = if lineNo >= 1 and lineNo <= textLines.len: textLines[lineNo - 1] else: ""
        result.add BlameLine(
          line: lineNo,
          hash: hex,
          shortHash: shortHex,
          author: author,
          time: ts,
          summary: summary,
          text: txt,
        )

  # --- worktrees -----------------------------------------------------------

  proc worktreesOfLib*(repoPath: string): seq[WorktreeInfo] =
    ## List main + linked worktrees in-process via libgit2.
    let opened = openRepo(repoPath)
    if opened.repo == nil:
      return @[]
    let repo = opened.repo
    defer: git_repository_free(repo)

    # Main worktree entry — if `repoPath` is a linked worktree, resolve its main repo
    let wtMeta = detectWorktreeMeta(repoPath)
    let mainPath =
      if wtMeta.worktreeOf.len > 0: wtMeta.worktreeOf
      else:
        let wd = normalizePath(safeStr(git_repository_workdir(repo)))
        if wd.len > 0: wd else: normalizePath(repoPath)
    var mainBranch = ""
    var mainHead = ""
    let mainOpened = if pathKey(mainPath) != pathKey(repoPath): openRepo(mainPath) else: opened
    let mainRepo = if mainOpened.repo != nil: mainOpened.repo else: repo
    if git_repository_head_unborn(mainRepo) != 1:
      var headRef: GitReference = nil
      if git_repository_head(addr headRef, mainRepo) == 0 and headRef != nil:
        defer: git_reference_free(headRef)
        mainHead = oidHex(git_reference_target(headRef))
        if git_repository_head_detached(mainRepo) != 1:
          mainBranch = safeStr(git_reference_shorthand(headRef))
    if mainOpened.repo != nil and mainOpened.repo != repo:
      git_repository_free(mainOpened.repo)
    result.add WorktreeInfo(
      path: mainPath,
      branch: mainBranch,
      head: mainHead,
      locked: false,
      isMain: true,
    )

    var names: GitStrarray
    if git_worktree_list(addr names, repo) == 0:
      defer: git_strarray_dispose(addr names)
      for i in 0'u ..< names.count:
        let wname = safeStr(names.strings[i])
        var wt: GitWorktree = nil
        if git_worktree_lookup(addr wt, repo, wname.cstring) != 0 or wt == nil:
          continue
        let wtPath = normalizePath(safeStr(git_worktree_path(wt)))
        var reason: GitBuf
        let locked = git_worktree_is_locked(addr reason, wt) > 0
        git_buf_dispose(addr reason)
        git_worktree_free(wt)

        var wtBranch = ""
        var wtHead = ""
        let wtOpen = openRepo(wtPath)
        if wtOpen.repo != nil:
          var wHead: GitReference = nil
          if git_repository_head(addr wHead, wtOpen.repo) == 0 and wHead != nil:
            wtHead = oidHex(git_reference_target(wHead))
            if git_repository_head_detached(wtOpen.repo) != 1:
              wtBranch = safeStr(git_reference_shorthand(wHead))
            git_reference_free(wHead)
          git_repository_free(wtOpen.repo)
        result.add WorktreeInfo(
          path: wtPath,
          branch: wtBranch,
          head: wtHead,
          locked: locked,
          isMain: false,
        )
