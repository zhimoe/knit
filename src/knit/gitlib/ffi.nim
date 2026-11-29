## Raw libgit2 C ABI bindings and handle helpers (docs/04, AGENTS.md §3).
##
## Hard constraint: ALL `importc` bindings to libgit2 stay confined to this module.
## Every libgit2 handle is opened and freed within a single call via `defer`.

when defined(knitLibgit2):
  import std/locks

  const hdr = "<git2.h>"

  type
    GitRepositoryObj* {.importc: "git_repository", header: hdr, incompleteStruct.} = object
    GitRepository* = ptr GitRepositoryObj
    GitStatusListObj* {.importc: "git_status_list", header: hdr, incompleteStruct.} = object
    GitStatusList* = ptr GitStatusListObj
    GitRevwalkObj* {.importc: "git_revwalk", header: hdr, incompleteStruct.} = object
    GitRevwalk* = ptr GitRevwalkObj
    GitCommitObj* {.importc: "git_commit", header: hdr, incompleteStruct.} = object
    GitCommit* = ptr GitCommitObj
    GitReferenceObj* {.importc: "git_reference", header: hdr, incompleteStruct.} = object
    GitReference* = ptr GitReferenceObj
    GitReferenceIteratorObj* {.importc: "git_reference_iterator", header: hdr, incompleteStruct.} = object
    GitReferenceIterator* = ptr GitReferenceIteratorObj
    GitObjectObj* {.importc: "git_object", header: hdr, incompleteStruct.} = object
    GitObject* = ptr GitObjectObj
    GitTreeObj* {.importc: "git_tree", header: hdr, incompleteStruct.} = object
    GitTree* = ptr GitTreeObj
    GitTreeEntryObj* {.importc: "git_tree_entry", header: hdr, incompleteStruct.} = object
    GitTreeEntry* = ptr GitTreeEntryObj
    GitBlobObj* {.importc: "git_blob", header: hdr, incompleteStruct.} = object
    GitBlob* = ptr GitBlobObj
    GitDiffObj* {.importc: "git_diff", header: hdr, incompleteStruct.} = object
    GitDiff* = ptr GitDiffObj
    GitPatchObj* {.importc: "git_patch", header: hdr, incompleteStruct.} = object
    GitPatch* = ptr GitPatchObj
    GitBlameObj* {.importc: "git_blame", header: hdr, incompleteStruct.} = object
    GitBlame* = ptr GitBlameObj
    GitWorktreeObj* {.importc: "git_worktree", header: hdr, incompleteStruct.} = object
    GitWorktree* = ptr GitWorktreeObj
    GitIndexObj* {.importc: "git_index", header: hdr, incompleteStruct.} = object
    GitIndex* = ptr GitIndexObj

    GitOid* {.importc: "git_oid", header: hdr, bycopy.} = object
      id*: array[20, uint8]

    GitTime* {.importc: "git_time", header: hdr, bycopy.} = object
      time*: int64
      offset*: cint
      sign*: char

    GitSignature* {.importc: "git_signature", header: hdr, bycopy.} = object
      name*: cstring
      email*: cstring
      `when`*: GitTime

    GitStrarray* {.importc: "git_strarray", header: hdr, bycopy.} = object
      strings*: ptr UncheckedArray[cstring]
      count*: csize_t

    GitBuf* {.importc: "git_buf", header: hdr, bycopy.} = object
      `ptr`*: cstring
      reserved*: csize_t
      size*: csize_t

    GitDiffFile* {.importc: "git_diff_file", header: hdr, bycopy.} = object
      id*: GitOid
      path*: cstring
      size*: uint64
      flags*: uint32
      mode*: uint16
      id_abbrev*: uint16

    GitDiffDelta* {.importc: "git_diff_delta", header: hdr, bycopy.} = object
      status*: cint
      flags*: uint32
      similarity*: uint16
      nfiles*: uint16
      old_file*: GitDiffFile
      new_file*: GitDiffFile

    GitStatusEntry* {.importc: "git_status_entry", header: hdr, bycopy.} = object
      status*: cuint
      head_to_index*: ptr GitDiffDelta
      index_to_workdir*: ptr GitDiffDelta

    GitStatusOptions* {.importc: "git_status_options", header: hdr, bycopy.} = object
      version*: cuint
      show*: cint
      flags*: cuint
      pathspec*: GitStrarray
      baseline*: GitTree
      rename_threshold*: uint16

    GitDiffOptions* {.importc: "git_diff_options", header: hdr, bycopy.} = object
      version*: cuint
      flags*: uint32
      ignore_submodules*: cint
      pathspec*: GitStrarray
      context_lines*: uint32
      interhunk_lines*: uint32

    GitDiffFindOptions* {.importc: "git_diff_find_options", header: hdr, bycopy.} = object
      version*: cuint
      flags*: uint32
      rename_threshold*: uint16

    GitDiffHunk* {.importc: "git_diff_hunk", header: hdr, bycopy.} = object
      old_start*: cint
      old_lines*: cint
      new_start*: cint
      new_lines*: cint
      header_len*: csize_t
      header*: array[128, char]

    GitDiffLine* {.importc: "git_diff_line", header: hdr, bycopy.} = object
      origin*: char
      old_lineno*: cint
      new_lineno*: cint
      num_lines*: cint
      content_len*: csize_t
      content_offset*: int64
      content*: cstring

    GitBlameOptions* {.importc: "git_blame_options", header: hdr, bycopy.} = object
      version*: cuint
      flags*: cuint
      min_match_characters*: uint16
      newest_commit*: GitOid
      oldest_commit*: GitOid
      min_line*: csize_t
      max_line*: csize_t

    GitBlameHunk* {.importc: "git_blame_hunk", header: hdr, bycopy.} = object
      lines_in_hunk*: csize_t
      final_commit_id*: GitOid
      final_start_line_number*: csize_t
      final_signature*: ptr GitSignature
      orig_commit_id*: GitOid
      orig_path*: cstring
      orig_start_line_number*: csize_t
      orig_signature*: ptr GitSignature
      boundary*: char

    GitError* {.importc: "git_error", header: hdr, bycopy.} = object
      message*: cstring
      klass*: cint

  const
    GIT_REPOSITORY_OPEN_NO_SEARCH* = 1'u32
    GIT_STATUS_OPTIONS_VERSION* = 1'u32
    GIT_STATUS_SHOW_INDEX_AND_WORKDIR* = 0'i32
    GIT_STATUS_OPT_INCLUDE_UNTRACKED* = (1'u32 shl 0)
    GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS* = (1'u32 shl 4)
    GIT_STATUS_OPT_RENAMES_HEAD_TO_INDEX* = (1'u32 shl 7)
    GIT_STATUS_OPT_RENAMES_INDEX_TO_WORKDIR* = (1'u32 shl 8)

    GIT_STATUS_INDEX_NEW* = (1'u32 shl 0)
    GIT_STATUS_INDEX_MODIFIED* = (1'u32 shl 1)
    GIT_STATUS_INDEX_DELETED* = (1'u32 shl 2)
    GIT_STATUS_INDEX_RENAMED* = (1'u32 shl 3)
    GIT_STATUS_INDEX_TYPECHANGE* = (1'u32 shl 4)
    GIT_STATUS_WT_NEW* = (1'u32 shl 7)
    GIT_STATUS_WT_MODIFIED* = (1'u32 shl 8)
    GIT_STATUS_WT_DELETED* = (1'u32 shl 9)
    GIT_STATUS_WT_TYPECHANGE* = (1'u32 shl 10)
    GIT_STATUS_WT_RENAMED* = (1'u32 shl 11)
    GIT_STATUS_CONFLICTED* = (1'u32 shl 15)

    GIT_SORT_TOPOLOGICAL* = (1'u32 shl 0)
    GIT_SORT_TIME* = (1'u32 shl 1)

    GIT_OBJECT_COMMIT* = 1'i32
    GIT_OBJECT_TREE* = 2'i32
    GIT_OBJECT_BLOB* = 3'i32

    GIT_DIFF_OPTIONS_VERSION* = 1'u32
    GIT_DIFF_FIND_OPTIONS_VERSION* = 1'u32
    GIT_DIFF_INCLUDE_UNTRACKED* = (1'u32 shl 3)
    GIT_DIFF_RECURSE_UNTRACKED_DIRS* = (1'u32 shl 4)
    GIT_DIFF_INCLUDE_TYPECHANGE* = (1'u32 shl 6)
    GIT_DIFF_DISABLE_PATHSPEC_MATCH* = (1'u32 shl 12)
    GIT_DIFF_IGNORE_WHITESPACE* = (1'u32 shl 22)
    GIT_DIFF_SHOW_UNTRACKED_CONTENT* = (1'u32 shl 25)
    GIT_DIFF_FIND_RENAMES* = (1'u32 shl 0)
    GIT_DIFF_FLAG_BINARY* = (1'u32 shl 0)

    GIT_DELTA_ADDED* = 1'i32
    GIT_DELTA_DELETED* = 2'i32
    GIT_DELTA_MODIFIED* = 3'i32
    GIT_DELTA_RENAMED* = 4'i32
    GIT_DELTA_COPIED* = 5'i32
    GIT_DELTA_UNTRACKED* = 7'i32
    GIT_DELTA_TYPECHANGE* = 8'i32
    GIT_DELTA_CONFLICTED* = 10'i32

    GIT_BLAME_OPTIONS_VERSION* = 1'u32
    GIT_BLAME_TRACK_COPIES_SAME_FILE* = (1'u32 shl 0)
    GIT_BLAME_TRACK_COPIES_SAME_COMMIT_MOVES* = (1'u32 shl 1)

    GIT_ITEROVER* = -31'i32

  proc git_libgit2_init*(): cint {.importc, header: hdr.}
  proc git_error_last*(): ptr GitError {.importc, header: hdr.}
  proc git_oid_tostr*(outBuf: cstring, n: csize_t, id: ptr GitOid): cstring {.importc, header: hdr.}
  proc git_oid_fromstrp*(outId: ptr GitOid, str: cstring): cint {.importc, header: hdr.}
  proc git_strarray_dispose*(arr: ptr GitStrarray) {.importc, header: hdr.}
  proc git_buf_dispose*(buf: ptr GitBuf) {.importc, header: hdr.}

  proc git_repository_open_ext*(outRepo: ptr GitRepository, path: cstring,
      flags: cuint, ceilingDirs: cstring): cint {.importc, header: hdr.}
  proc git_repository_free*(repo: GitRepository) {.importc, header: hdr.}
  proc git_repository_head*(outRef: ptr GitReference, repo: GitRepository): cint {.importc, header: hdr.}
  proc git_repository_head_detached*(repo: GitRepository): cint {.importc, header: hdr.}
  proc git_repository_head_unborn*(repo: GitRepository): cint {.importc, header: hdr.}
  proc git_repository_workdir*(repo: GitRepository): cstring {.importc, header: hdr.}
  proc git_repository_index*(outIdx: ptr GitIndex, repo: GitRepository): cint {.importc, header: hdr.}
  proc git_index_free*(idx: GitIndex) {.importc, header: hdr.}

  proc git_reference_lookup*(outRef: ptr GitReference, repo: GitRepository,
      name: cstring): cint {.importc, header: hdr.}
  proc git_reference_free*(r: GitReference) {.importc, header: hdr.}
  proc git_reference_name*(r: GitReference): cstring {.importc, header: hdr.}
  proc git_reference_shorthand*(r: GitReference): cstring {.importc, header: hdr.}
  proc git_reference_target*(r: GitReference): ptr GitOid {.importc, header: hdr.}
  proc git_reference_symbolic_target*(r: GitReference): cstring {.importc, header: hdr.}
  proc git_reference_resolve*(outRef: ptr GitReference, r: GitReference): cint {.importc, header: hdr.}
  proc git_reference_peel*(outObj: ptr GitObject, r: GitReference, objType: cint): cint {.importc, header: hdr.}
  proc git_reference_iterator_new*(outIter: ptr GitReferenceIterator,
      repo: GitRepository): cint {.importc, header: hdr.}
  proc git_reference_next*(outRef: ptr GitReference,
      iter: GitReferenceIterator): cint {.importc, header: hdr.}
  proc git_reference_iterator_free*(iter: GitReferenceIterator) {.importc, header: hdr.}

  proc git_branch_upstream*(outRef: ptr GitReference,
      branch: GitReference): cint {.importc, header: hdr.}
  proc git_graph_ahead_behind*(ahead, behind: ptr csize_t, repo: GitRepository,
      local, upstream: ptr GitOid): cint {.importc, header: hdr.}

  proc git_status_options_init*(opts: ptr GitStatusOptions,
      version: cuint): cint {.importc, header: hdr.}
  proc git_status_list_new*(outList: ptr GitStatusList, repo: GitRepository,
      opts: ptr GitStatusOptions): cint {.importc, header: hdr.}
  proc git_status_list_entrycount*(list: GitStatusList): csize_t {.importc, header: hdr.}
  proc git_status_byindex*(list: GitStatusList,
      idx: csize_t): ptr GitStatusEntry {.importc, header: hdr.}
  proc git_status_list_free*(list: GitStatusList) {.importc, header: hdr.}

  proc git_revwalk_new*(outWalk: ptr GitRevwalk, repo: GitRepository): cint {.importc, header: hdr.}
  proc git_revwalk_sorting*(walk: GitRevwalk, sortMode: cuint): cint {.importc, header: hdr.}
  proc git_revwalk_push*(walk: GitRevwalk, id: ptr GitOid): cint {.importc, header: hdr.}
  proc git_revwalk_push_head*(walk: GitRevwalk): cint {.importc, header: hdr.}
  proc git_revwalk_next*(outId: ptr GitOid, walk: GitRevwalk): cint {.importc, header: hdr.}
  proc git_revwalk_free*(walk: GitRevwalk) {.importc, header: hdr.}

  proc git_revparse_single*(outObj: ptr GitObject, repo: GitRepository,
      spec: cstring): cint {.importc, header: hdr.}
  proc git_object_peel*(peeled: ptr GitObject, obj: GitObject,
      targetType: cint): cint {.importc, header: hdr.}
  proc git_object_id*(obj: GitObject): ptr GitOid {.importc, header: hdr.}
  proc git_object_free*(obj: GitObject) {.importc, header: hdr.}

  proc git_commit_lookup*(outCommit: ptr GitCommit, repo: GitRepository,
      id: ptr GitOid): cint {.importc, header: hdr.}
  proc git_commit_free*(commit: GitCommit) {.importc, header: hdr.}
  proc git_commit_id*(commit: GitCommit): ptr GitOid {.importc, header: hdr.}
  proc git_commit_parentcount*(commit: GitCommit): cuint {.importc, header: hdr.}
  proc git_commit_parent_id*(commit: GitCommit, n: cuint): ptr GitOid {.importc, header: hdr.}
  proc git_commit_parent*(outParent: ptr GitCommit, commit: GitCommit,
      n: cuint): cint {.importc, header: hdr.}
  proc git_commit_author*(commit: GitCommit): ptr GitSignature {.importc, header: hdr.}
  proc git_commit_time*(commit: GitCommit): int64 {.importc, header: hdr.}
  proc git_commit_message*(commit: GitCommit): cstring {.importc, header: hdr.}
  proc git_commit_summary*(commit: GitCommit): cstring {.importc, header: hdr.}
  proc git_commit_tree*(outTree: ptr GitTree, commit: GitCommit): cint {.importc, header: hdr.}

  proc git_tree_free*(tree: GitTree) {.importc, header: hdr.}
  proc git_tree_entry_bypath*(outEntry: ptr GitTreeEntry, root: GitTree,
      path: cstring): cint {.importc, header: hdr.}
  proc git_tree_entry_id*(entry: GitTreeEntry): ptr GitOid {.importc, header: hdr.}
  proc git_tree_entry_free*(entry: GitTreeEntry) {.importc, header: hdr.}

  proc git_blob_lookup*(outBlob: ptr GitBlob, repo: GitRepository,
      id: ptr GitOid): cint {.importc, header: hdr.}
  proc git_blob_rawcontent*(blob: GitBlob): pointer {.importc, header: hdr.}
  proc git_blob_rawsize*(blob: GitBlob): int64 {.importc, header: hdr.}
  proc git_blob_is_binary*(blob: GitBlob): cint {.importc, header: hdr.}
  proc git_blob_free*(blob: GitBlob) {.importc, header: hdr.}

  proc git_diff_options_init*(opts: ptr GitDiffOptions,
      version: cuint): cint {.importc, header: hdr.}
  proc git_diff_find_options_init*(opts: ptr GitDiffFindOptions,
      version: cuint): cint {.importc, header: hdr.}
  proc git_diff_tree_to_tree*(outDiff: ptr GitDiff, repo: GitRepository,
      oldTree, newTree: GitTree, opts: ptr GitDiffOptions): cint {.importc, header: hdr.}
  proc git_diff_tree_to_index*(outDiff: ptr GitDiff, repo: GitRepository,
      oldTree: GitTree, index: GitIndex, opts: ptr GitDiffOptions): cint {.importc, header: hdr.}
  proc git_diff_index_to_workdir*(outDiff: ptr GitDiff, repo: GitRepository,
      index: GitIndex, opts: ptr GitDiffOptions): cint {.importc, header: hdr.}
  proc git_diff_find_similar*(diff: GitDiff,
      opts: ptr GitDiffFindOptions): cint {.importc, header: hdr.}
  proc git_diff_num_deltas*(diff: GitDiff): csize_t {.importc, header: hdr.}
  proc git_diff_get_delta*(diff: GitDiff, idx: csize_t): ptr GitDiffDelta {.importc, header: hdr.}
  proc git_diff_free*(diff: GitDiff) {.importc, header: hdr.}

  proc git_patch_from_diff*(outPatch: ptr GitPatch, diff: GitDiff,
      idx: csize_t): cint {.importc, header: hdr.}
  proc git_patch_free*(patch: GitPatch) {.importc, header: hdr.}
  proc git_patch_get_delta*(patch: GitPatch): ptr GitDiffDelta {.importc, header: hdr.}
  proc git_patch_num_hunks*(patch: GitPatch): csize_t {.importc, header: hdr.}
  proc git_patch_line_stats*(totalContext, totalAdditions, totalDeletions: ptr csize_t,
      patch: GitPatch): cint {.importc, header: hdr.}
  proc git_patch_get_hunk*(outHunk: pointer, linesInHunk: ptr csize_t,
      patch: GitPatch, hunkIdx: csize_t): cint {.importc, header: hdr.}
  proc git_patch_get_line_in_hunk*(outLine: pointer, patch: GitPatch,
      hunkIdx, lineIdx: csize_t): cint {.importc, header: hdr.}

  proc git_blame_options_init*(opts: ptr GitBlameOptions,
      version: cuint): cint {.importc, header: hdr.}
  proc git_blame_file*(outBlame: ptr GitBlame, repo: GitRepository,
      path: cstring, opts: ptr GitBlameOptions): cint {.importc, header: hdr.}
  proc git_blame_get_hunk_count*(blame: GitBlame): uint32 {.importc, header: hdr.}
  proc git_blame_get_hunk_byindex*(blame: GitBlame,
      index: uint32): ptr GitBlameHunk {.importc, header: hdr.}
  proc git_blame_free*(blame: GitBlame) {.importc, header: hdr.}

  proc git_worktree_list*(outArr: ptr GitStrarray,
      repo: GitRepository): cint {.importc, header: hdr.}
  proc git_worktree_lookup*(outWt: ptr GitWorktree, repo: GitRepository,
      name: cstring): cint {.importc, header: hdr.}
  proc git_worktree_path*(wt: GitWorktree): cstring {.importc, header: hdr.}
  proc git_worktree_is_locked*(reason: ptr GitBuf,
      wt: GitWorktree): cint {.importc, header: hdr.}
  proc git_worktree_free*(wt: GitWorktree) {.importc, header: hdr.}

  # --- initialisation & helpers --------------------------------------------

  var
    initLockObj: Lock
    initialized = false

  initLock(initLockObj)

  proc ensureInit*() =
    acquire(initLockObj)
    if not initialized:
      discard git_libgit2_init()
      initialized = true
    release(initLockObj)

  proc lastGitErr*(): string =
    let err = git_error_last()
    if err != nil and err.message != nil:
      $err.message
    else:
      "libgit2 error"

  proc oidHex*(id: ptr GitOid): string =
    if id == nil:
      return ""
    var buf: array[41, char]
    discard git_oid_tostr(cast[cstring](addr buf[0]), 41, id)
    $cast[cstring](addr buf[0])

  proc oidHex*(id: GitOid): string =
    var copy = id
    oidHex(addr copy)

  proc safeStr*(p: cstring): string =
    if p == nil: "" else: $p

  proc deltaStatusChar*(status: cint): string =
    case status
    of GIT_DELTA_ADDED, GIT_DELTA_UNTRACKED: "A"
    of GIT_DELTA_DELETED: "D"
    of GIT_DELTA_RENAMED: "R"
    of GIT_DELTA_COPIED: "C"
    of GIT_DELTA_CONFLICTED: "U"
    else: "M"

  proc openRepo*(repoPath: string): tuple[repo: GitRepository, err: string] =
    ensureInit()
    var r: GitRepository = nil
    let rc = git_repository_open_ext(addr r, repoPath.cstring,
                                     GIT_REPOSITORY_OPEN_NO_SEARCH, nil)
    if rc != 0 or r == nil:
      return (nil, lastGitErr())
    (r, "")

  proc headTreeOf*(repo: GitRepository): GitTree =
    var headRef: GitReference = nil
    if git_repository_head(addr headRef, repo) != 0 or headRef == nil:
      return nil
    defer: git_reference_free(headRef)
    var obj: GitObject = nil
    if git_reference_peel(addr obj, headRef, GIT_OBJECT_TREE) != 0 or obj == nil:
      return nil
    cast[GitTree](obj)

  proc stripTrailingNewline*(s: string): string =
    result = s
    if result.len > 0 and result[^1] == '\n':
      result.setLen(result.len - 1)
    if result.len > 0 and result[^1] == '\r':
      result.setLen(result.len - 1)

