## Git CLI write operations: stage, patch, discard, commit, reset, cherry-pick, revert, stash.

import std/[monotimes, os, strutils, tables, times]

import ../types
import ./runner

proc bookmarkBefore*(repoPath, op: string) =
  ## docs/04 §8: a durable pointer to the pre-operation HEAD.
  let head = runGit(repoPath, ["rev-parse", "HEAD"])
  if head.code == 0 and head.output.strip().len > 0:
    discard runGit(repoPath, ["update-ref",
      "refs/knit/before-" & op & "-" & $getTime().toUnix, head.output.strip()],
      timeoutMs = 30_000)

proc createStashSnapshot*(repoPath, label: string): string =
  ## Create a detached stash commit without modifying working tree (docs/04 §8).
  let snapshot = runGit(repoPath, ["stash", "create", label], timeoutMs = 30_000)
  let sha = snapshot.output.strip()
  if snapshot.code == 0 and sha.len > 0:
    let refName = "refs/knit/snapshots/" & $getTime().toUnix & "-" & $getMonoTime().ticks
    discard runGit(repoPath, ["update-ref", refName, sha], timeoutMs = 30_000)
    return sha
  ""

proc resetTo*(repoPath, rev, mode: string): GitResult =
  ## Reset HEAD to `rev` with mode `soft | mixed | hard`.
  ## Hard reset always snapshots dirty state first (docs/04 §8).
  if mode notin ["soft", "mixed", "hard"]:
    return GitResult(code: -1, error: "不支持的 reset 模式：" & mode)
  bookmarkBefore(repoPath, "reset-" & mode)
  if mode == "hard":
    discard createStashSnapshot(repoPath, "knit:before-reset-hard")
  runGit(repoPath, ["reset", "--" & mode, rev], timeoutMs = 120_000, retryLock = true)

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
  discard createStashSnapshot(repoPath, "knit:before-discard-hunk")
  var args = @["apply", "--whitespace=nowarn"]
  if reverse:
    args.add "--reverse"
  args.add "-"
  result = runGit(repoPath, args, stdin = patch, timeoutMs = 120_000)

proc discardFiles*(repoPath: string, paths: seq[string]): GitResult =
  ## Guarded by the UI: snapshots tracked changes before restoring, and removes
  ## selected untracked / newly-staged files safely within the repository root.
  if paths.len == 0:
    return GitResult(code: 0)
  discard createStashSnapshot(repoPath, "knit:discard-snapshot")
  var lsArgs = @["ls-files", "-z", "--"]
  lsArgs.add paths
  let tRes = runGit(repoPath, lsArgs, okCodes = @[0, 1])
  var trackedSet: Table[string, bool]
  if tRes.code == 0:
    for p in tRes.output.split('\0'):
      if p.len > 0:
        trackedSet[p] = true
  var tracked: seq[string]
  var untracked: seq[string]
  for p in paths:
    if trackedSet.hasKey(p):
      tracked.add p
    else:
      untracked.add p
  result = GitResult(code: 0)
  if tracked.len > 0:
    # Unstage if staged, then check which files remain tracked in HEAD/index.
    if hasHeadCommit(repoPath):
      var unstageArgs = @["restore", "--staged", "--"]
      unstageArgs.add tracked
      discard runGit(repoPath, unstageArgs, timeoutMs = 60_000, okCodes = @[0, 1, 128])
    else:
      var rmArgs = @["rm", "--cached", "-f", "--"]
      rmArgs.add tracked
      discard runGit(repoPath, rmArgs, timeoutMs = 60_000, okCodes = @[0, 1, 128])
    var afterArgs = @["ls-files", "-z", "--"]
    afterArgs.add tracked
    let afterRes = runGit(repoPath, afterArgs, okCodes = @[0, 1])
    var stillTrackedSet: Table[string, bool]
    if afterRes.code == 0:
      for p in afterRes.output.split('\0'):
        if p.len > 0:
          stillTrackedSet[p] = true
    var stillTracked: seq[string]
    for p in tracked:
      if stillTrackedSet.hasKey(p):
        stillTracked.add p
      else:
        untracked.add p
    if stillTracked.len > 0:
      var args = @["restore", "--worktree", "--"]
      args.add stillTracked
      result = runGit(repoPath, args, timeoutMs = 120_000, retryLock = true)
      if result.code != 0:
        return
  for p in untracked:
    if p.len == 0 or p.isAbsolute or ".." in p.replace('\\', '/').split('/'):
      continue
    let full = normalizedPath(repoPath / p)
    if isPathUnder(full, repoPath):
      try:
        if fileExists(full):
          removeFile(full)
        elif dirExists(full):
          removeDir(full)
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

proc cherryPick*(repoPath, hash: string): GitResult =
  bookmarkBefore(repoPath, "cherry-pick")
  runGit(repoPath, ["cherry-pick", hash], timeoutMs = 120_000)

proc revertCommit*(repoPath, hash: string): GitResult =
  bookmarkBefore(repoPath, "revert")
  runGit(repoPath, ["revert", "--no-commit", hash], timeoutMs = 120_000)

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
  bookmarkBefore(repoPath, "cherry-pick")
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
