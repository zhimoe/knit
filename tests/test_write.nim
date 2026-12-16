{.used.}
## Write path: staging, commit (stdin/hooks/amend), shelf patch round-trip.

import std/[os, strutils, unittest]

import ../src/knit/gitops
import ./fixtures

suite "stage / unstage":
  test "git add and restore --staged keep the index in sync":
    let repo = makeRepo("stage-files")
    discard writeAndCommit(repo, "a.txt", "one\n", "init")
    writeFile(repo / "a.txt", "two\n")
    check stageFiles(repo, @["a.txt"], true).code == 0
    var staged = runGit(repo, ["diff", "--cached", "--name-only"]).output.strip()
    check staged == "a.txt"
    check stageFiles(repo, @["a.txt"], false).code == 0
    staged = runGit(repo, ["diff", "--cached", "--name-only"]).output.strip()
    check staged.len == 0

suite "rename staging":
  test "unstage and re-stage a rename moves both paths together":
    let repo = makeRepo("rename-paths")
    discard writeAndCommit(repo, "a.txt", "hello\n", "init")
    check runGit(repo, ["mv", "a.txt", "b.txt"]).code == 0
    check runGit(repo, ["diff", "--cached", "--name-only"]).output.strip().contains("b.txt")

    # The page passes oldPath + path for rename entries.
    check stageFiles(repo, @["a.txt", "b.txt"], false).code == 0
    let cached = runGit(repo, ["diff", "--cached", "--name-only"]).output.strip()
    check cached.len == 0
    check fileExists(repo / "b.txt")
    check not fileExists(repo / "a.txt")

    check stageFiles(repo, @["a.txt", "b.txt"], true).code == 0
    let nameStatus = runGit(repo, ["diff", "--cached", "--name-status"]).output.strip()
    check nameStatus.startsWith("R")

  test "discard restores a staged deletion and undoes a staged rename":
    let repo = makeRepo("rename-discard")
    discard writeAndCommit(repo, "a.txt", "hello\n", "init")

    removeFile(repo / "a.txt")
    check runGit(repo, ["add", "-A"]).code == 0
    check runGit(repo, ["diff", "--cached", "--name-only"]).output.strip() == "a.txt"
    check discardFiles(repo, @["a.txt"]).code == 0
    check fileExists(repo / "a.txt")
    check runGit(repo, ["diff", "--cached", "--name-only"]).output.strip().len == 0

    check runGit(repo, ["mv", "a.txt", "b.txt"]).code == 0
    check discardFiles(repo, @["a.txt", "b.txt"]).code == 0
    check fileExists(repo / "a.txt")
    check not fileExists(repo / "b.txt")
    check runGit(repo, ["diff", "--cached", "--name-only"]).output.strip().len == 0
    check runGit(repo, ["status", "--porcelain"]).output.strip().len == 0

  test "discard removes a staged new file in an unborn repository":
    let repo = getTempDir() / "knit-test" / "discard-unborn"
    removeDir(repo)
    createDir(repo)
    check runGit(repo, ["init", "-q", "-b", "main"]).code == 0
    discard runGit(repo, ["config", "user.name", "knit test"])
    discard runGit(repo, ["config", "user.email", "test@knit.local"])
    writeFile(repo / "fresh.txt", "new\n")
    check stageFiles(repo, @["fresh.txt"], true).code == 0
    check discardFiles(repo, @["fresh.txt"]).code == 0
    check not fileExists(repo / "fresh.txt")
    check runGit(repo, ["status", "--porcelain"]).output.strip().len == 0
    removeDir(repo)

suite "commit":
  test "message goes through stdin and amend replaces the subject":
    let repo = makeRepo("commit-stdin")
    discard writeAndCommit(repo, "a.txt", "one\n", "init")
    writeFile(repo / "a.txt", "two\n")
    check stageFiles(repo, @["a.txt"], true).code == 0
    let res = commitStaged(repo, "feat(x): subject\n\nbody line\n", false)
    check res.code == 0
    let subject = runGit(repo, ["log", "-1", "--format=%s"]).output.strip()
    check subject == "feat(x): subject"
    let body = runGit(repo, ["log", "-1", "--format=%b"]).output.strip()
    check "body line" in body

    writeFile(repo / "a.txt", "three\n")
    check stageFiles(repo, @["a.txt"], true).code == 0
    let amend = commitStaged(repo, "fix(x): amended\n", true)
    check amend.code == 0
    let amended = runGit(repo, ["log", "-1", "--format=%s"]).output.strip()
    check amended == "fix(x): amended"
    let count = runGit(repo, ["rev-list", "--count", "HEAD"]).output.strip()
    check count == "2"

  test "hook failure keeps the index and returns stderr":
    when defined(windows):
      skip()
    else:
      let repo = makeRepo("commit-hook")
      discard writeAndCommit(repo, "a.txt", "one\n", "init")
      let hooks = repo / ".git" / "hooks"
      createDir(hooks)
      writeFile(hooks / "pre-commit", "#!/bin/sh\necho hook says no >&2\nexit 1\n")
      setFilePermissions(hooks / "pre-commit", {fpUserExec, fpUserRead, fpUserWrite})
      writeFile(repo / "a.txt", "two\n")
      check stageFiles(repo, @["a.txt"], true).code == 0
      let res = commitStaged(repo, "feat: blocked\n", false)
      check res.code != 0
      check "hook says no" in res.output or "hook says no" in res.error
      let count = runGit(repo, ["rev-list", "--count", "HEAD"]).output.strip()
      check count == "1"
      let cached = runGit(repo, ["diff", "--cached", "--name-only"]).output.strip()
      check cached == "a.txt"

  test "commit and push sets upstream on a fresh remote":
    let repo = makeRepo("commit-push")
    discard writeAndCommit(repo, "a.txt", "one\n", "init")
    let remote = getTempDir() / "knit-test" / "remote.git"
    removeDir(remote)
    discard runGit(getTempDir(), ["init", "--bare", "-q", remote])
    check runGit(repo, ["remote", "add", "origin", remote]).code == 0
    writeFile(repo / "a.txt", "two\n")
    check stageFiles(repo, @["a.txt"], true).code == 0
    let res = commitStaged(repo, "feat: push\n", false)
    check res.code == 0
    let pushed = pushCurrent(repo)
    check pushed.code == 0
    let upstream = runGit(repo, ["rev-parse", "--abbrev-ref", "@{u}"]).output.strip()
    check upstream.startsWith("origin/")

suite "shelf patch round-trip":
  test "working tree patch applies after a restore":
    let repo = makeRepo("shelf-patch")
    discard writeAndCommit(repo, "a.txt", "one\ntwo\n", "init")
    writeFile(repo / "a.txt", "one\nTWO\n")
    let patchPath = getTempDir() / "knit-test" / "shelf-test.patch"
    createDir(patchPath.parentDir)
    discard writeWorkdirPatch(repo, patchPath)
    check fileExists(patchPath)
    check "diff --git" in readFile(patchPath)
    discard runGit(repo, ["restore", "--worktree", "--", "a.txt"])
    check readFile(repo / "a.txt") == "one\ntwo\n"
    let applied = applyPatchFile(repo, patchPath)
    check applied.code == 0
    check readFile(repo / "a.txt") == "one\nTWO\n"

suite "merge commits":
  test "cherry-pick and revert use mainline 1":
    let repo = makeRepo("merge-commit-ops")
    let base = writeAndCommit(repo, "base.txt", "base\n", "base")
    check runGit(repo, ["checkout", "-q", "-b", "side"]).code == 0
    discard writeAndCommit(repo, "side.txt", "side\n", "side commit")
    check runGit(repo, ["checkout", "-q", "main"]).code == 0
    discard writeAndCommit(repo, "main.txt", "main\n", "main commit")
    check runGit(repo, ["merge", "--no-ff", "side", "-m", "merge side"]).code == 0
    let mergeHash = headOf(repo)

    # Cherry-pick onto a fresh branch from base: applies the side change only.
    check runGit(repo, ["checkout", "-q", "-b", "target", base]).code == 0
    let picked = cherryPick(repo, mergeHash)
    check picked.code == 0
    check fileExists(repo / "side.txt")
    check not fileExists(repo / "main.txt")

    # Reverting the merge on main removes the side branch change.
    check runGit(repo, ["checkout", "-q", "main"]).code == 0
    let reverted = revertCommit(repo, mergeHash)
    check reverted.code == 0
    check activeRepoOp(repo) == "revert"
    check runGit(repo, ["diff", "--cached", "--name-only"]).output.strip() == "side.txt"
    check repoOpAction(repo, "revert", "continue").code == 0
    check activeRepoOp(repo) == ""
    check not fileExists(repo / "side.txt")

suite "guardrails":
  test "reset --hard snapshots dirty worktree before resetting":
    let repo = makeRepo("guard-reset")
    let h1 = writeAndCommit(repo, "a.txt", "v1\n", "c1")
    discard writeAndCommit(repo, "a.txt", "v2\n", "c2")
    writeFile(repo / "a.txt", "dirty work\n")
    let res = resetTo(repo, h1, "hard")
    check res.code == 0
    check headOf(repo) == h1
    check readFile(repo / "a.txt") == "v1\n"
    let refs = runGit(repo, ["for-each-ref", "refs/knit/snapshots/"]).output.strip()
    check refs.len > 0

  test "force push with lease refuses protected branches":
    let repo = makeRepo("guard-force")
    discard writeAndCommit(repo, "a.txt", "v1\n", "c1")
    let branch = runGit(repo, ["rev-parse", "--abbrev-ref", "HEAD"]).output.strip()
    let blocked = pushForceWithLease(repo, @[branch])
    check blocked.code != 0
    check "受保护分支" in blocked.error

suite "daily branch & remote operations":
  test "create, checkout, merge (clean & conflict), delete, fetch, pull and discard untracked":
    let repo = makeRepo("branch-ops")
    discard writeAndCommit(repo, "a.txt", "v1\n", "init")
    let mainBranch = runGit(repo, ["rev-parse", "--abbrev-ref", "HEAD"]).output.strip()

    # Create & checkout feature branch
    check createBranch(repo, "feat/x", "HEAD", checkout = true).code == 0
    check runGit(repo, ["rev-parse", "--abbrev-ref", "HEAD"]).output.strip() == "feat/x"
    discard writeAndCommit(repo, "b.txt", "feat\n", "feat commit")

    # Checkout main & clean merge
    check checkoutBranch(repo, mainBranch).code == 0
    check mergeBranch(repo, "feat/x").code == 0
    check fileExists(repo / "b.txt")

    # Delete merged branch succeeds; protected branch refused
    check deleteBranch(repo, "feat/x", false, @[mainBranch]).code == 0
    check deleteBranch(repo, mainBranch, false, @[mainBranch]).code != 0

    # Conflict merge + abort
    check createBranch(repo, "feat/conf", "HEAD", checkout = true).code == 0
    discard writeAndCommit(repo, "a.txt", "theirs\n", "conf theirs")
    check checkoutBranch(repo, mainBranch).code == 0
    discard writeAndCommit(repo, "a.txt", "ours\n", "conf ours")
    let mres = mergeBranch(repo, "feat/conf")
    check mres.code != 0
    check mergeInProgress(repo)
    check mergeAbort(repo).code == 0
    check not mergeInProgress(repo)

    # Fetch + pull from bare remote
    let remote = getTempDir() / "knit-test" / "branch-remote.git"
    removeDir(remote)
    discard runGit(getTempDir(), ["init", "--bare", "-q", remote])
    check runGit(repo, ["remote", "add", "origin", remote]).code == 0
    check pushCurrent(repo).code == 0
    check fetchAll(repo).code == 0
    check pullCurrent(repo, rebase = false).code == 0

    # Discard both tracked and untracked files
    writeFile(repo / "a.txt", "dirty\n")
    writeFile(repo / "untracked.tmp", "temp\n")
    check discardFiles(repo, @["a.txt", "untracked.tmp"]).code == 0
    check readFile(repo / "a.txt") == "ours\n"
    check not fileExists(repo / "untracked.tmp")

suite "destructive operation preflight":
  test "failed snapshot ref preserves index, worktree and HEAD":
    let repo = makeRepo("blocked-snapshot")
    discard writeAndCommit(repo, "a", "old\n", "first")
    let tip = writeAndCommit(repo, "a", "base\n", "second")
    writeFile(repo / "a", "index\n")
    check stageFiles(repo, @["a"], true).code == 0
    writeFile(repo / "a", "local\n")
    check runGit(repo, ["update-ref", "refs/knit/snapshots", tip]).code == 0
    let patch = runGit(repo, ["diff"]).output
    check discardFiles(repo, @["a"]).code != 0
    check applyWorkdirPatch(repo, patch).code != 0
    check resetTo(repo, "HEAD~1", "hard").code != 0
    check headOf(repo) == tip
    check readFile(repo / "a") == "local\n"
    check runGit(repo, ["show", ":a"]).output == "index\n"

  test "hard reset protects untracked and ignored paths including file-directory swaps":
    let repo = makeRepo("reset-collisions")
    discard writeAndCommit(repo, "a", "target", "file")
    let target = writeAndCommit(repo, "b/child", "target", "tree")
    removeFile(repo / "a")
    removeDir(repo / "b")
    writeFile(repo / ".gitignore", "a\n")
    let tip = commitAll(repo, "remove")
    writeFile(repo / "a", "ignored")
    check resetTo(repo, target, "hard").code != 0
    check readFile(repo / "a") == "ignored"
    removeFile(repo / "a")
    createDir(repo / "a")
    writeFile(repo / "a" / "local", "mine")
    check resetTo(repo, target, "hard").code != 0
    check readFile(repo / "a" / "local") == "mine"
    removeDir(repo / "a")
    writeFile(repo / "b", "mine")
    check resetTo(repo, target, "hard").code != 0
    check readFile(repo / "b") == "mine"
    check headOf(repo) == tip
    removeFile(repo / "b")
    createDir(repo / "b")
    writeFile(repo / "b" / "child", "mine")
    check resetTo(repo, target, "hard").code != 0
    check readFile(repo / "b" / "child") == "mine"
    moveFile(repo / "b" / "child", repo / "b" / "other")
    check resetTo(repo, target, "hard").code == 0
    check readFile(repo / "b" / "other") == "mine"
    check headOf(repo) == target

  test "stale deletion consent and recreated files cannot bypass snapshots":
    let repo = makeRepo("stale-discard")
    discard writeAndCommit(repo, "a", "original", "init")
    writeFile(repo / "new", "mine")
    check discardFiles(repo, @["new"], checkDeletes = true).code != 0
    check readFile(repo / "new") == "mine"
    check runGit(repo, ["rm", "a"]).code == 0
    writeFile(repo / "a", "recreated")
    check discardFiles(repo, @["a"]).code != 0
    check readFile(repo / "a") == "recreated"
