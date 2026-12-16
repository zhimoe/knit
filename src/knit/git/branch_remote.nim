## Git CLI branch, merge, tag, remote, worktree, and clone/init operations.

import std/[os, strutils, tables]

import ../types
import ./[runner, write_cli]

type
  RemoteInfo* = object
    name*: string
    fetchUrl*: string
    pushUrl*: string

proc pushCurrent*(repoPath: string, includeTags = false): GitResult =
  let branchRes = runGit(repoPath, ["rev-parse", "--abbrev-ref", "HEAD"])
  if branchRes.code != 0:
    return branchRes
  let branch = branchRes.output.strip()
  if branch.len == 0 or branch == "HEAD":
    return GitResult(code: -1, error: "detached HEAD，无法推送")
  let upstream = runGit(repoPath, ["rev-parse", "--abbrev-ref",
                                  "--symbolic-full-name", "@{u}"],
                        okCodes = @[0, 128])
  if upstream.code == 0 and upstream.output.strip().len > 0:
    var args = @["push"]
    if includeTags:
      args.add "--follow-tags"
    result = runGit(repoPath, args, timeoutMs = 300_000)
  else:
    let remotes = runGit(repoPath, ["remote"])
    let remote = if remotes.code == 0 and remotes.output.strip().len > 0:
                   remotes.output.strip().splitLines()[0]
                 else: "origin"
    var args = @["push", "--set-upstream", remote, branch]
    if includeTags:
      args.add "--follow-tags"
    result = runGit(repoPath, args, timeoutMs = 300_000)

proc pushForceWithLease*(repoPath: string, protectedBranches: seq[string]): GitResult =
  ## Force push using --force-with-lease; refuses protected branches (docs/04 §8).
  let branchRes = runGit(repoPath, ["rev-parse", "--abbrev-ref", "HEAD"])
  if branchRes.code != 0:
    return branchRes
  let branch = branchRes.output.strip()
  if branch.len == 0 or branch == "HEAD":
    return GitResult(code: -1, error: "detached HEAD，无法推送")
  for pb in protectedBranches:
    if pb == branch:
      return GitResult(code: -1, error: "受保护分支 " & branch & " 禁止 force push")
  runGit(repoPath, ["push", "--force-with-lease"], timeoutMs = 300_000)

proc pruneWorktrees*(repoPath: string): GitResult =
  runGit(repoPath, ["worktree", "prune"], timeoutMs = 30_000)

# --- daily branch & remote operations --------------------------------------

proc fetchAll*(repoPath: string): GitResult =
  ## Fetch all remotes and prune stale remote-tracking refs (docs/04 §4).
  runGit(repoPath, ["fetch", "--all", "--prune"], timeoutMs = 300_000)

proc pullCurrent*(repoPath: string, rebase = false): GitResult =
  ## Pull current branch from upstream (optional --rebase).
  var args = @["pull"]
  if rebase:
    args.add "--rebase"
  runGit(repoPath, args, timeoutMs = 300_000, retryLock = true)

proc checkoutBranch*(repoPath, target: string): GitResult =
  ## Checkout a local branch, tag, commit, or remote-tracking branch.
  if target.strip().len == 0:
    return GitResult(code: -1, error: "分支名不能为空")
  # If target looks like `origin/feat` and no local `feat` exists, track it.
  if '/' in target:
    let checkLocal = runGit(repoPath, ["show-ref", "--verify", "--quiet",
                                       "refs/heads/" & target], okCodes = @[0, 1])
    if checkLocal.code != 0:
      let checkRemote = runGit(repoPath, ["show-ref", "--verify", "--quiet",
                                          "refs/remotes/" & target], okCodes = @[0, 1])
      if checkRemote.code == 0:
        return runGit(repoPath, ["checkout", "--track", target],
                      timeoutMs = 120_000, retryLock = true)
  runGit(repoPath, ["checkout", target], timeoutMs = 120_000, retryLock = true)

proc createBranch*(repoPath, name, startPoint: string, checkout = true): GitResult =
  ## Create a new branch from `startPoint` (default HEAD) and optionally check it out.
  let clean = name.strip()
  if clean.len == 0:
    return GitResult(code: -1, error: "新分支名不能为空")
  let base = if startPoint.strip().len > 0: startPoint.strip() else: "HEAD"
  if checkout:
    runGit(repoPath, ["checkout", "-b", clean, base], timeoutMs = 120_000, retryLock = true)
  else:
    runGit(repoPath, ["branch", clean, base], timeoutMs = 60_000, retryLock = true)

proc deleteBranch*(repoPath, name: string, force = false,
                   protectedBranches: seq[string] = @["main", "master"]): GitResult =
  ## Delete a local branch; refuses current branch and protected branches.
  let clean = name.strip()
  if clean.len == 0:
    return GitResult(code: -1, error: "分支名不能为空")
  if clean in protectedBranches:
    return GitResult(code: -1, error: "受保护分支 " & clean & " 禁止删除")
  let cur = runGit(repoPath, ["rev-parse", "--abbrev-ref", "HEAD"])
  if cur.code == 0 and cur.output.strip() == clean:
    return GitResult(code: -1, error: "无法删除当前检出的分支：" & clean)
  let flag = if force: "-D" else: "-d"
  runGit(repoPath, ["branch", flag, clean], timeoutMs = 60_000, retryLock = true)

proc mergeBranch*(repoPath, branch: string): GitResult =
  ## Merge `branch` into current HEAD; records pre-merge bookmark first.
  let clean = branch.strip()
  if clean.len == 0:
    return GitResult(code: -1, error: "缺少要合并的分支名")
  requireBookmark(repoPath, "merge")
  runGit(repoPath, ["merge", "--no-edit", clean], timeoutMs = 120_000, retryLock = true)

proc mergeAbort*(repoPath: string): GitResult =
  runGit(repoPath, ["merge", "--abort"], timeoutMs = 120_000, retryLock = true)

proc mergeInProgress*(repoPath: string): bool =
  let gd = gitDirOf(repoPath)
  gd.len > 0 and fileExists(gd / "MERGE_HEAD")

proc activeRepoOp*(repoPath: string): string =
  ## Detect in-progress multi-step git operation via `.git/*_HEAD` markers.
  let gd = gitDirOf(repoPath)
  if gd.len == 0:
    return ""
  if fileExists(gd / "MERGE_HEAD"): return "merge"
  if fileExists(gd / "CHERRY_PICK_HEAD"): return "cherry-pick"
  if fileExists(gd / "REVERT_HEAD"): return "revert"
  ""

proc repoOpAction*(repoPath, op, action: string): GitResult =
  ## Execute `--continue` / `--abort` / `--skip` for merge, cherry-pick, or revert.
  if op notin ["merge", "cherry-pick", "revert"]:
    return GitResult(code: -1, error: "不支持的操作类型：" & op)
  if action notin ["continue", "abort", "skip"]:
    return GitResult(code: -1, error: "不支持的动作：" & action)
  if op == "merge" and action == "skip":
    return GitResult(code: -1, error: "merge 不支持 --skip")
  let extraEnv = if action == "continue": @[("GIT_EDITOR", "true")] else: @[]
  runGit(repoPath, [op, "--" & action], timeoutMs = 120_000,
         extraEnv = extraEnv, retryLock = true)

proc renameBranch*(repoPath, oldName, newName: string,
                   protectedBranches: seq[string] = @["main", "master"]): GitResult =
  let src = oldName.strip()
  let dst = newName.strip()
  if src.len == 0 or dst.len == 0:
    return GitResult(code: -1, error: "分支名不能为空")
  if src == dst:
    return GitResult(code: 0)
  if src in protectedBranches:
    return GitResult(code: -1, error: "受保护分支 " & src & " 禁止重命名")
  runGit(repoPath, ["branch", "-m", src, dst], timeoutMs = 60_000, retryLock = true)

proc deleteRemoteBranch*(repoPath, remoteRef: string,
                         protectedBranches: seq[string] = @["main", "master"]): GitResult =
  let clean = remoteRef.strip()
  let slash = clean.find('/')
  if slash <= 0 or slash >= clean.len - 1:
    return GitResult(code: -1, error: "无效的远端分支名：" & clean)
  let remote = clean[0 ..< slash]
  let branch = clean[slash + 1 .. ^1]
  if branch in protectedBranches:
    return GitResult(code: -1, error: "受保护远端分支 " & branch & " 禁止删除")
  runGit(repoPath, ["push", remote, "--delete", branch], timeoutMs = 300_000)

proc rebaseOntoBranch*(repoPath, onto: string): GitResult =
  let clean = onto.strip()
  if clean.len == 0:
    return GitResult(code: -1, error: "目标分支不能为空")
  requireBookmark(repoPath, "rebase")
  runGit(repoPath, ["rebase", clean], timeoutMs = 120_000, retryLock = true)

proc listWorktrees*(repoPath: string): GitResult =
  runGit(repoPath, ["worktree", "list", "--porcelain"])

proc addWorktree*(repoPath, dir, branch, startPoint: string): GitResult =
  runGit(repoPath, ["worktree", "add", dir, "-b", branch, startPoint],
         timeoutMs = 120_000)

proc removeWorktree*(repoPath, dir: string): GitResult =
  runGit(repoPath, ["worktree", "remove", dir], timeoutMs = 120_000)

proc createTag*(repoPath, name, target, message: string): GitResult =
  let clean = name.strip()
  if clean.len == 0:
    return GitResult(code: -1, error: "Tag 名称不能为空")
  let rev = if target.strip().len > 0: target.strip() else: "HEAD"
  let msg = message.strip()
  if msg.len > 0:
    runGit(repoPath, ["tag", "-a", clean, "-m", msg, rev], timeoutMs = 60_000)
  else:
    runGit(repoPath, ["tag", clean, rev], timeoutMs = 60_000)

proc deleteTag*(repoPath, name: string, deleteRemote = false): GitResult =
  let clean = name.strip()
  if clean.len == 0:
    return GitResult(code: -1, error: "Tag 名称不能为空")
  result = runGit(repoPath, ["tag", "-d", clean], timeoutMs = 60_000)
  if result.code == 0 and deleteRemote:
    let remotes = runGit(repoPath, ["remote"])
    let remote = if remotes.code == 0 and remotes.output.strip().len > 0:
                   remotes.output.strip().splitLines()[0]
                 else: "origin"
    result = runGit(repoPath, ["push", remote, ":refs/tags/" & clean], timeoutMs = 120_000)

proc pushTag*(repoPath, name: string): GitResult =
  let remotes = runGit(repoPath, ["remote"])
  let remote = if remotes.code == 0 and remotes.output.strip().len > 0:
                 remotes.output.strip().splitLines()[0]
               else: "origin"
  let clean = name.strip()
  if clean.len == 0 or clean == "--all":
    runGit(repoPath, ["push", remote, "--tags"], timeoutMs = 300_000)
  else:
    runGit(repoPath, ["push", remote, "refs/tags/" & clean], timeoutMs = 300_000)

proc listRemotes*(repoPath: string): seq[RemoteInfo] =
  let res = runGit(repoPath, ["remote", "-v"])
  if res.code != 0:
    return @[]
  var byName: Table[string, RemoteInfo]
  var order: seq[string]
  for line in res.output.splitLines():
    let trimmed = line.strip()
    if trimmed.len == 0:
      continue
    let tabIdx = trimmed.find('\t')
    if tabIdx <= 0:
      continue
    let name = trimmed[0 ..< tabIdx].strip()
    let rest = trimmed[tabIdx + 1 .. ^1].strip()
    var url = rest
    var kind = "fetch"
    if rest.endsWith("(fetch)"):
      url = rest[0 ..< rest.len - "(fetch)".len].strip()
      kind = "fetch"
    elif rest.endsWith("(push)"):
      url = rest[0 ..< rest.len - "(push)".len].strip()
      kind = "push"
    if not byName.hasKey(name):
      byName[name] = RemoteInfo(name: name)
      order.add name
    var info = byName[name]
    if kind == "fetch":
      info.fetchUrl = url
    else:
      info.pushUrl = url
    byName[name] = info
  for name in order:
    result.add byName[name]

proc addRemote*(repoPath, name, url: string): GitResult =
  let n = name.strip()
  let u = url.strip()
  if n.len == 0 or u.len == 0:
    return GitResult(code: -1, error: "远端名称与 URL 不能为空")
  runGit(repoPath, ["remote", "add", n, u], timeoutMs = 30_000)

proc setRemoteUrl*(repoPath, name, url: string): GitResult =
  let n = name.strip()
  let u = url.strip()
  if n.len == 0 or u.len == 0:
    return GitResult(code: -1, error: "远端名称与 URL 不能为空")
  runGit(repoPath, ["remote", "set-url", n, u], timeoutMs = 30_000)

proc removeRemote*(repoPath, name: string): GitResult =
  let n = name.strip()
  if n.len == 0:
    return GitResult(code: -1, error: "远端名称不能为空")
  runGit(repoPath, ["remote", "remove", n], timeoutMs = 30_000)

proc cloneRepo*(url, parentDir, folderName: string): tuple[res: GitResult, dest: string] =
  let u = url.strip()
  if u.len == 0:
    return (GitResult(code: -1, error: "仓库 URL 不能为空"), "")
  if parentDir.len == 0 or not dirExists(parentDir):
    return (GitResult(code: -1, error: "目标父目录不存在"), "")
  var name = folderName.strip()
  if name.len == 0:
    var tail = u.replace('\\', '/')
    while tail.endsWith("/"):
      tail.setLen(tail.len - 1)
    let slash = tail.rfind('/')
    if slash >= 0:
      tail = tail[slash + 1 .. ^1]
    elif ':' in tail:
      tail = tail[tail.rfind(':') + 1 .. ^1]
    if tail.endsWith(".git"):
      tail = tail[0 ..< tail.len - 4]
    name = tail.strip()
  if name.len == 0 or '/' in name or '\\' in name or name == "." or name == "..":
    return (GitResult(code: -1, error: "无效的目标文件夹名称"), "")
  let dest = normalizePath(parentDir / name)
  if dirExists(dest) or fileExists(dest):
    return (GitResult(code: -1, error: "目标目录已存在：" & name), dest)
  let res = runGit(parentDir, ["clone", "--", u, dest], timeoutMs = 300_000)
  (res, dest)

proc initRepo*(dir, defaultBranch: string): tuple[res: GitResult, dest: string] =
  let clean = dir.strip()
  if clean.len == 0:
    return (GitResult(code: -1, error: "目标目录不能为空"), "")
  try:
    createDir(clean)
  except CatchableError as e:
    return (GitResult(code: -1, error: "无法创建目录：" & e.msg), "")
  let branch = if defaultBranch.strip().len > 0: defaultBranch.strip() else: "main"
  let res = runGit(clean, ["init", "-b", branch], timeoutMs = 30_000)
  (res, normalizePath(clean))
