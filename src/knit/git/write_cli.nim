## Git CLI write operations: stage, patch, discard, commit, reset, cherry-pick, revert, stash.

import std/[monotimes, os, sets, strutils, times]

when defined(macosx) or defined(windows):
  from std/unicode import toLower

import ../types
import ./runner

proc failed(res: GitResult): bool =
  res.code != 0 or res.timedOut or res.outputTruncated

proc bookmarkBefore*(repoPath, op: string): GitResult =
  let head = runGit(repoPath, ["rev-parse", "--verify", "--quiet", "HEAD"])
  if head.code == 1 and not head.timedOut:
    return GitResult(code: 0) # unborn branch
  if head.failed or head.output.strip().len == 0:
    return GitResult(code: -1, error: "无法检查 HEAD，已取消操作")
  let name = "refs/knit/before-" & op & "-" & $getTime().toUnix & "-" & $getMonoTime().ticks
  let saved = runGit(repoPath, ["update-ref", name, head.output.strip(), ""])
  if saved.failed:
    return GitResult(code: -1, error: "无法保存 HEAD 书签，已取消操作：" & saved.error)

template requireBookmark*(repoPath, op: string) =
  let saved = bookmarkBefore(repoPath, op)
  if saved.code != 0:
    return saved

proc createStashSnapshot*(repoPath, label: string): string =
  ## Create a detached stash commit without modifying working tree (docs/04 §8).
  let snapshot = runGit(repoPath, ["stash", "create", label], timeoutMs = 30_000)
  let sha = snapshot.output.strip()
  if not snapshot.failed and sha.len > 0:
    let refName = "refs/knit/snapshots/" & $getTime().toUnix & "-" & $getMonoTime().ticks
    let saved = runGit(repoPath, ["update-ref", refName, sha, ""])
    if not saved.failed:
      return sha
  ""

proc resetKey(path: string): string =
  when defined(macosx) or defined(windows):
    # Be conservative on platforms where the default filesystem folds case.
    toLower(normalizePath(path))
  else:
    path.strip(leading = false, chars = {'/'})

proc checkResetPaths(repoPath, target: string): GitResult =
  # Omitting --exclude-standard deliberately includes ignored files.
  let local = runGit(repoPath, ["ls-files", "--others", "-z"])
  if local.failed or local.error.len > 0:
    return GitResult(code: -1, error: "无法检查未跟踪文件，已取消硬重置")
  if local.output.len == 0: return
  let tree = runGit(repoPath, ["ls-tree", "-r", "-z", "--name-only", target])
  if tree.failed or tree.error.len > 0:
    return GitResult(code: -1, error: "无法读取目标目录树，已取消硬重置")
  var files, dirs: HashSet[string]
  for path in tree.output.split('\0'):
    if path.len == 0: continue
    let key = resetKey(path)
    files.incl key
    for i, c in key:
      if c == '/': dirs.incl key[0 ..< i]
  for path in local.output.split('\0'):
    if path.len == 0: continue
    let key = resetKey(path)
    var collision = key in files or key in dirs
    for i, c in key:
      if c == '/' and key[0 ..< i] in files:
        collision = true
        break
    if collision:
      return GitResult(code: -1, error: "硬重置会覆盖未跟踪或忽略的路径，请先移走：" & path)

proc resetTo*(repoPath, rev, mode: string): GitResult =
  if mode notin ["soft", "mixed", "hard"]:
    return GitResult(code: -1, error: "不支持的 reset 模式：" & mode)
  # Pin moving refs (including reflog expressions) throughout preflight.
  let resolved = runGit(repoPath, ["rev-parse", "--verify", "--end-of-options", rev & "^{commit}"])
  if resolved.failed:
    return GitResult(code: -1, error: "无法解析重置目标：" & rev)
  let target = resolved.output.strip()
  if mode == "hard":
    let paths = checkResetPaths(repoPath, target)
    if paths.code != 0: return paths
    let dirty = runGit(repoPath, ["status", "--porcelain", "--untracked-files=no"])
    if dirty.failed or dirty.error.len > 0:
      return GitResult(code: -1, error: "无法检查工作区，已取消硬重置")
    if dirty.output.len > 0 and createStashSnapshot(repoPath, "knit:before-reset-hard").len == 0:
      return GitResult(code: -1, error: "无法创建安全快照，已取消 reset --hard")
  requireBookmark(repoPath, "reset-" & mode)
  runGit(repoPath, ["reset", "--" & mode, target, "--"], timeoutMs = 120_000, retryLock = true)

proc addFile*(repoPath, path: string): GitResult =
  runGit(repoPath, ["add", "--", path], timeoutMs = 120_000)

proc hasHeadCommit(repoPath: string): bool =
  runGit(repoPath, ["rev-parse", "--verify", "HEAD"], okCodes = @[0, 1, 128]).code == 0

proc stageFiles*(repoPath: string, paths: seq[string], staged: bool): GitResult =
  if paths.len == 0:
    return GitResult(code: 0)
  if staged:
    var args = @["add", "-A", "--"]
    args.add paths
    result = runGit(repoPath, args, timeoutMs = 120_000)
  else:
    if not hasHeadCommit(repoPath):
      var args = @["rm", "--cached", "-f", "--"]
      args.add paths
      return runGit(repoPath, args, timeoutMs = 120_000)
    var args = @["restore", "--staged", "--"]
    args.add paths
    result = runGit(repoPath, args, timeoutMs = 120_000)
    if result.code != 0 and "unknown option" in result.error:
      var fallback = @["reset", "HEAD", "--"]
      fallback.add paths
      result = runGit(repoPath, fallback, timeoutMs = 120_000)

proc applyCachedPatch*(repoPath, patch: string, reverse: bool): GitResult =
  if patch.strip().len == 0:
    return GitResult(code: 0)
  var args = @["apply", "--cached", "--whitespace=nowarn"]
  if reverse:
    args.add "--reverse"
  args.add "-"
  result = runGit(repoPath, args, stdin = patch, timeoutMs = 120_000)

proc applyWorkdirPatch*(repoPath, patch: string, reverse = true): GitResult =
  ## Apply/reverse a hunk or line-level patch directly on the working tree.
  if patch.strip().len == 0:
    return GitResult(code: 0)
  if createStashSnapshot(repoPath, "knit:before-discard-hunk").len == 0:
    return GitResult(code: -1,
      error: "无法创建安全快照（工作区可能已无改动），已取消丢弃")
  var args = @["apply", "--whitespace=nowarn"]
  if reverse:
    args.add "--reverse"
  args.add "-"
  result = runGit(repoPath, args, stdin = patch, timeoutMs = 120_000)

proc discardFiles*(repoPath: string, paths: seq[string],
                   expectedDeletes: seq[string] = @[], checkDeletes = false): GitResult =
  ## Guarded by the UI: snapshots tracked changes before restoring. Paths that
  ## exist in HEAD are restored from HEAD (this also handles staged deletions
  ## and rename pairs); staged new files are removed from index + worktree;
  ## untracked files are removed from disk.
  if paths.len == 0:
    return GitResult(code: 0)
  let head = runGit(repoPath, ["rev-parse", "--verify", "--quiet", "HEAD"])
  if head.timedOut or head.code notin [0, 1]:
    return GitResult(code: -1, error: "无法检查 HEAD，已取消放弃更改")
  let hasHead = head.code == 0
  var validated: seq[tuple[p, full: string]]
  for rawPath in paths:
    let p = when defined(windows): rawPath.replace('\\', '/')
            else: rawPath
    if p.len == 0 or p.isAbsolute or ".." in p.split('/'):
      return GitResult(code: -1, error: "拒绝操作仓库之外的路径")
    var parent = repoPath
    for component in p.split('/'):
      if component.toLowerAscii == ".git" or symlinkExists(parent):
        return GitResult(code: -1, error: "拒绝操作 Git 元数据或通过符号链接访问的路径")
      parent = parent / component
    let full = normalizedPath(repoPath / p)
    if not isPathUnder(full, repoPath):
      return GitResult(code: -1, error: "拒绝操作仓库之外的路径")
    validated.add (p, full)

  var pathArgs: seq[string]
  for t in validated:
    pathArgs.add t.p
  var headSet = initHashSet[string]()
  if hasHead and pathArgs.len > 0:
    let headRes = runGit(repoPath,
      @["--literal-pathspecs", "ls-tree", "-r", "-z", "--name-only", "HEAD", "--"] & pathArgs,
      timeoutMs = 30_000)
    if headRes.failed:
      return GitResult(code: -1, error: "无法检查文件状态，已取消放弃更改")
    else:
      for p in headRes.output.split('\0'):
        if p.len > 0:
          headSet.incl p
  var indexSet = initHashSet[string]()
  if pathArgs.len > 0:
    let indexRes = runGit(repoPath, @["--literal-pathspecs", "ls-files", "-z", "--"] & pathArgs,
                          okCodes = @[0, 1], timeoutMs = 30_000)
    if indexRes.failed:
      return GitResult(code: -1, error: "无法检查文件状态，已取消放弃更改")
    else:
      for p in indexRes.output.split('\0'):
        if p.len > 0:
          indexSet.incl p

  var trackedHead, stagedNew, untracked: seq[string]
  for t in validated:
    if headSet.contains(t.p):
      trackedHead.add t.p
    elif indexSet.contains(t.p):
      stagedNew.add t.p
    else:
      untracked.add t.p

  if checkDeletes:
    let direct = if hasHead: untracked else: pathArgs
    if direct.toHashSet != expectedDeletes.toHashSet:
      return GitResult(code: -1, error: "文件状态已改变，请刷新后重新确认删除范围")

  # Refuse nested repositories and directories that still contain tracked
  # files before mutating anything (discard must only delete untracked paths).
  for t in validated:
    if headSet.contains(t.p) or not dirExists(t.full):
      continue
    if dirExists(t.full / ".git") or fileExists(t.full / ".git"):
      return GitResult(code: -1, error: "拒绝删除嵌套 Git 仓库：" & t.p)
    let trackedUnder = runGit(repoPath, ["--literal-pathspecs", "ls-files", "-z", "--", t.p],
                              okCodes = @[0, 1], timeoutMs = 30_000)
    if trackedUnder.failed or trackedUnder.output.len > 0:
      return GitResult(code: -1, error: "拒绝删除包含已跟踪文件的目录：" & t.p)

  for t in validated:
    if t.p in headSet and t.p notin indexSet and
        (fileExists(t.full) or dirExists(t.full) or symlinkExists(t.full)):
      return GitResult(code: -1, error: "暂存删除后出现同名未跟踪文件，请先移走：" & t.p)

  if hasHead and (trackedHead.len > 0 or stagedNew.len > 0):
    # A tracked discard must never proceed without its safety snapshot.
    if createStashSnapshot(repoPath, "knit:discard-snapshot").len == 0:
      return GitResult(code: -1,
        error: "无法创建安全快照（工作区可能已无改动），已取消放弃更改")

  result = GitResult(code: 0)
  if trackedHead.len > 0:
    let restored = runGit(repoPath, @["--literal-pathspecs", "checkout", "HEAD", "--"] & trackedHead,
                          timeoutMs = 120_000, retryLock = true)
    if restored.code != 0:
      return restored
  if stagedNew.len > 0:
    let unstaged = runGit(repoPath, @["--literal-pathspecs", "rm", "--cached", "-f", "--"] & stagedNew,
                          timeoutMs = 60_000)
    if unstaged.code != 0:
      return unstaged

  for t in validated:
    if headSet.contains(t.p):
      continue
    try:
      if symlinkExists(t.full) or fileExists(t.full):
        removeFile(t.full)
      elif dirExists(t.full):
        removeDir(t.full)
    except CatchableError as e:
      return GitResult(code: -1, error: e.msg)

proc commitStaged*(repoPath, message: string, amend: bool,
                   noVerify = false): GitResult =
  ## Message goes over stdin (docs/04 §4); hooks run normally unless
  ## `noVerify` is explicitly enabled via settings.
  var args = @["commit", "-F", "-", "--cleanup=strip"]
  if amend:
    args.add "--amend"
  if noVerify:
    args.add "--no-verify"
  result = runGit(repoPath, args, stdin = message, timeoutMs = 120_000)

proc getGitIdentity*(repoPath: string): tuple[name, email: string] =
  let n = runGit(repoPath, ["config", "--get", "user.name"], okCodes = @[0, 1])
  let e = runGit(repoPath, ["config", "--get", "user.email"], okCodes = @[0, 1])
  if n.code == 0: result.name = n.output.strip()
  if e.code == 0: result.email = e.output.strip()

proc setGitIdentity*(repoPath, name, email: string, globalScope = false): GitResult =
  let cleanName = name.strip()
  let cleanEmail = email.strip()
  if cleanName.len == 0 or cleanEmail.len == 0:
    return GitResult(code: -1, error: "用户名和邮箱不能为空")
  let scopeFlag = if globalScope: "--global" else: "--local"
  let r1 = runGit(repoPath, ["config", scopeFlag, "user.name", cleanName], timeoutMs = 15_000)
  if r1.code != 0:
    return r1
  runGit(repoPath, ["config", scopeFlag, "user.email", cleanEmail], timeoutMs = 15_000)

proc parentCount*(repoPath, hash: string): int =
  ## Number of parents for `hash`; 0 when it cannot be resolved.
  let res = runGit(repoPath, ["rev-list", "--parents", "-n", "1", hash])
  if res.code != 0:
    return 0
  let parts = res.output.strip().splitWhitespace()
  if parts.len == 0: 0 else: parts.len - 1

proc cherryPick*(repoPath, hash: string): GitResult =
  requireBookmark(repoPath, "cherry-pick")
  var args = @["cherry-pick"]
  if parentCount(repoPath, hash) > 1:
    # Merge commits need a mainline; use the first parent like GitHub/GitLab.
    args.add "-m"
    args.add "1"
  args.add hash
  runGit(repoPath, args, timeoutMs = 120_000)

proc revertCommit*(repoPath, hash: string): GitResult =
  requireBookmark(repoPath, "revert")
  var args = @["revert", "--no-commit"]
  if parentCount(repoPath, hash) > 1:
    args.add "-m"
    args.add "1"
  args.add hash
  runGit(repoPath, args, timeoutMs = 120_000)

proc createPatch*(repoPath, hash, outDir: string): GitResult =
  runGit(repoPath, ["format-patch", "-1", hash, "-o", outDir],
         timeoutMs = 30_000)

proc stashPush*(repoPath, message: string): GitResult =
  runGit(repoPath, ["stash", "push", "--include-untracked", "-m", message],
         timeoutMs = 120_000)

proc stashList*(repoPath: string): GitResult =
  runGit(repoPath, ["stash", "list", "--format=%gd%x1f%gs%x1f%ct"])

proc stashApply*(repoPath, refName: string): GitResult =
  runGit(repoPath, ["stash", "apply", refName], timeoutMs = 120_000)

proc stashPop*(repoPath, refName: string): GitResult =
  runGit(repoPath, ["stash", "pop", refName], timeoutMs = 120_000)

proc applyPatchFile*(repoPath, path: string): GitResult =
  ## Shelf patches made by `git format-patch` start with `From `; working-tree
  ## diffs do not. Choose the matching apply mode (docs/04 §4).
  var head = ""
  try:
    let f = open(path, fmRead)
    defer: f.close()
    head = f.readLine()
  except CatchableError:
    return GitResult(code: -1, error: "无法读取 patch：" & path)
  if head.startsWith("From "):
    result = runGit(repoPath, ["am", "--3way", path], timeoutMs = 120_000)
  else:
    result = runGit(repoPath, ["apply", "--3way", path], timeoutMs = 120_000)

proc writeWorkdirPatch*(repoPath, path: string): GitResult =
  ## Snapshot current changes (staged + unstaged + untracked) as a patch that
  ## `git apply --3way` can consume later.
  let tracked =
    if hasHeadCommit(repoPath): runGit(repoPath, ["diff", "HEAD", "--binary"])
    else: runGit(repoPath, ["diff", "--cached", "--binary"])
  var text = tracked.output
  let untracked = runGit(repoPath, ["ls-files", "--others", "--exclude-standard", "-z"])
  if untracked.code == 0:
    for p in untracked.output.split('\0'):
      if p.len == 0:
        continue
      let single = runGit(repoPath, ["diff", "--no-index", "--binary", "--",
                                     "/dev/null", p], okCodes = @[0, 1])
      if single.output.len > 0:
        text.add single.output
  if text.strip().len == 0:
    return GitResult(code: -1, error: "没有可保存的改动")
  result = GitResult(code: 0, output: text)
  try:
    let parent = path.parentDir
    if parent.len > 0:
      createDir(parent)
    writeFile(path, text)
  except CatchableError as e:
    result = GitResult(code: -1, error: e.msg)

proc cherryPickMany*(repoPath: string, hashes: seq[string]): GitResult =
  ## Cherry-pick one or more commits in order.
  var clean: seq[string]
  for h in hashes:
    let s = h.strip()
    if s.len > 0:
      clean.add s
  if clean.len == 0:
    return GitResult(code: -1, error: "缺少要 cherry-pick 的提交")
  for h in clean:
    if parentCount(repoPath, h) > 1:
      return GitResult(code: -1,
        error: "批量 Cherry-pick 不支持 merge commit，请单独处理 " &
               h[0 ..< min(7, h.len)])
  requireBookmark(repoPath, "cherry-pick")
  var args = @["cherry-pick"]
  args.add clean
  runGit(repoPath, args, timeoutMs = 120_000, retryLock = true)

proc addGitignorePattern*(repoPath, pattern: string): GitResult =
  let p = pattern.strip().replace('\\', '/')
  if p.len == 0 or '\n' in p or '\r' in p:
    return GitResult(code: -1, error: "无效的 .gitignore 规则")
  let ignoreFile = repoPath / ".gitignore"
  try:
    var existing = if fileExists(ignoreFile): readFile(ignoreFile) else: ""
    for line in existing.splitLines():
      if line.strip() == p:
        return GitResult(code: 0, output: "规则已存在")
    if existing.len > 0 and not existing.endsWith("\n"):
      existing.add "\n"
    existing.add p & "\n"
    writeFile(ignoreFile, existing)
    GitResult(code: 0, output: p)
  except CatchableError as e:
    GitResult(code: -1, error: e.msg)

proc resolveConflictSide*(repoPath, path, side: string): GitResult =
  ## Resolve a conflict (including binary files) by taking ours (HEAD) or theirs.
  if side notin ["ours", "theirs"]:
    return GitResult(code: -1, error: "无效的冲突保留方向：" & side)
  if path.len == 0 or path.isAbsolute or ".." in path.replace('\\', '/').split('/'):
    return GitResult(code: -1, error: "拒绝操作仓库之外的路径")
  let co = runGit(repoPath, ["checkout", "--" & side, "--", path],
                  timeoutMs = 60_000, retryLock = true)
  if co.code != 0:
    return co
  addFile(repoPath, path)
