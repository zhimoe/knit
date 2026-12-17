import std/[unittest, json, os, strutils, algorithm, tables, times, base64]
when not defined(windows):
  import std/atomics

import ../src/knit/[env, events, terminal, types, gitops, index, logger, store, services]
import ./fixtures
import ./test_diff
import ./test_merge
import ./test_write
import ./test_ipc
import ./test_gitlib
import ./test_rebase
import ./test_v04
import ./test_host_upgrade
import ./test_native

suite "status --porcelain=v2 -z":
  test "parses branch header, counts and flags":
    let raw = "# branch.oid 0123456789abcdef\0# branch.head main\0" &
              "# branch.ab +2 -1\0" &
              "1 .M N... 100644 100644 100644 aaa bbb src/a.ts\0" &
              "1 M. N... 100644 100644 100644 aaa bbb src/b.ts\0" &
              "? untracked.txt\0" &
              "u UU N... 100644 100644 100644 100644 aaa bbb ccc conflict.ts\0"
    let st = parseStatusV2(raw)
    check st.branch == "main"
    check not st.detached
    check st.head == "0123456789abcdef"
    check st.ahead == 2
    check st.behind == 1
    check st.dirty.unstaged == 1
    check st.dirty.staged == 1
    check st.dirty.untracked == 1
    check st.dirty.conflicted == 1

  test "rename records consume their original path":
    let raw = "2 R. N... 100644 100644 100644 aaa bbb R100 new.ts\0old.ts\0? extra.txt\0"
    let st = parseStatusV2(raw)
    check st.dirty.staged == 1
    check st.dirty.untracked == 1

  test "detached head has no branch":
    let raw = "# branch.oid deadbeef\0# branch.head (detached)\0"
    let st = parseStatusV2(raw)
    check st.detached
    check st.branch.len == 0

  test "initial repository":
    let raw = "# branch.oid (initial)\0# branch.head main\0"
    let st = parseStatusV2(raw)
    check st.head.len == 0
    check st.branch == "main"

suite "log parsing":
  test "fields, parents and body":
    let raw = "9f3c1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f\x1f7d21ab0\x1fzhimoe\x1fme@x.dev\x1f1700000000\x1fgit: 并行扫描\x1fbody line 1\nbody line 2\0"
    let commits = parseLog(raw)
    check commits.len == 1
    check commits[0].shortHash == "9f3c1a2"
    check commits[0].parents.len == 1
    check commits[0].authorName == "zhimoe"
    check commits[0].committedAt == 1700000000000'i64
    check commits[0].subject == "git: 并行扫描"
    check "body line 2" in commits[0].body

  test "refs are attached and names cleaned":
    var commits = parseLog("aaaaaaa1f\x1f\x1fzhimoe\x1fe@x\x1f1700000000\x1fsubject\x1f\0")
    attachRefs(commits, @[("aaaaaaa", "refs/heads/main"),
                          ("aaaaaaa", "refs/remotes/origin/main"),
                          ("aaaaaaa", "refs/tags/v1.0")])
    check commits[0].refs == @["main", "origin/main", "tag: v1.0"]

suite "identity":
  test "repoId is stable across separators and trailing slashes":
    check repoId("C:\\Users\\zhimoe\\code\\nimi") == repoId("C:/Users/zhimoe/code/nimi")
    check repoId("/tmp/knit-a/") == repoId("/tmp/knit-a")
    check repoId("/tmp/knit-a").len == 12
    check repoId("/tmp/knit-a") == repoId("/tmp/knit-a").toLowerAscii()

suite "scan":
  test "finds repos, skips globs, hidden dirs and nested repos":
    let root = getTempDir() / "knit-scan-test"
    removeDir(root)
    createDir(root)
    for repo in ["alpha", "beta"]:
      createDir(root / repo / ".git")
    createDir(root / "node_modules" / ".git")
    createDir(root / ".hidden" / ".git")
    createDir(root / "notarepo")
    createDir(root / "beta" / "nested" / ".git")   # nested repo stays invisible

    let res = scan(root, @["node_modules"], depth = 4)
    var names: seq[string]
    for repo in res.repos:
      names.add repo.name
    names.sort()
    check names == @["alpha", "beta"]
    check res.scanned >= 3
    check res.skipped >= 2
    removeDir(root)

  test "depth 2 finds both common layouts and does not descend further":
    let root = getTempDir() / "knit-scan-layout-test"
    removeDir(root)
    # Layout A: <root>/<repo>
    createDir(root / "repo-a" / ".git")
    createDir(root / "repo-b" / ".git")
    # Layout B: <root>/<lang>/<repo>
    for pair in [("py", "p1"), ("js", "j1"), ("zig", "z1"), ("rs", "r1")]:
      createDir(root / pair[0] / pair[1] / ".git")
    # Level 3 must stay invisible at depth 2.
    createDir(root / "py" / "group" / "too-deep" / ".git")
    defer: removeDir(root)

    let res = scan(root, @["node_modules"], depth = 2)
    var names: seq[string]
    for repo in res.repos:
      names.add repo.name
    names.sort()
    check names == @["j1", "p1", "r1", "repo-a", "repo-b", "z1"]
    check res.scanned >= 6

  test "scanWorkspace merges extra roots, direct repos and dedupes":
    let mainRoot = getTempDir() / "knit-scan-extra-main"
    let external = getTempDir() / "knit-scan-extra-external"
    let repoDir = getTempDir() / "knit-scan-extra-repo"
    for dir in [mainRoot, external, repoDir]:
      removeDir(dir)
      createDir(dir)
    defer:
      for dir in [mainRoot, external, repoDir]:
        removeDir(dir)

    # Main root covers both supported layouts.
    createDir(mainRoot / "direct" / ".git")
    createDir(mainRoot / "py" / "langrepo" / ".git")
    # Manually added directory: scanned at the same depth.
    createDir(external / "outside" / ".git")
    # Manually added repo: contributes only itself, never descends.
    createDir(repoDir / ".git")
    createDir(repoDir / "nested" / ".git")

    let res = scanWorkspace(mainRoot,
                            @[external, repoDir, mainRoot / "direct", repoDir],
                            @["node_modules"], 2, IndexCache())
    var names: seq[string]
    for repo in res.repos:
      names.add repo.name
    names.sort()
    check names == @["direct", "knit-scan-extra-repo", "langrepo", "outside"]

    # A workspace may consist solely of manually added roots.
    let onlyExtra = scanWorkspace("", @[repoDir], @[], 2, IndexCache())
    check onlyExtra.repos.len == 1
    check onlyExtra.repos[0].name == "knit-scan-extra-repo"

  test "incremental scan reuses unchanged directories via dirMtimes":
    let root = getTempDir() / "knit-inc-scan-test"
    removeDir(root)
    createDir(root / "a" / ".git")
    createDir(root / "group" / "b" / ".git")
    let globs = @["node_modules"]
    let first = scan(root, globs, depth = 4)
    check first.repos.len == 2
    check first.reusedDirs == 0
    check first.dirMtimes.len >= 2

    let cache = IndexCache(
      root: normalizePath(root),
      scanDepth: 4,
      excludeGlobs: globs,
      dirMtimes: first.dirMtimes,
      dirSubdirs: first.dirSubdirs,
      repos: first.repos,
    )
    let second = scanIncremental(root, globs, depth = 4, cache)
    check second.repos.len == 2
    check second.reusedDirs >= 2

    # Adding a new repo changes parent mtime and gets discovered.
    sleep(15)
    createDir(root / "group" / "c" / ".git")
    let third = scanIncremental(root, globs, depth = 4, cache)
    check third.repos.len == 3
    removeDir(root)

suite "concurrent status pool":
  test "8-way statusBatch returns every repo in order":
    var paths: seq[string]
    for i in 0 ..< 10:
      let r = makeRepo("pool-" & $i)
      discard writeAndCommit(r, "a.txt", "hello " & $i & "\n", "init " & $i)
      paths.add r
    let results = statusBatch(paths)
    check results.len == 10
    for i in 0 ..< 10:
      check results[i]{"name"}.getStr("") == "pool-" & $i
      check results[i]{"head"}.getStr("").len == 7

suite "settings":
  test "defaults include the exclusion rules from the spec":
    let s = defaultSettings()
    check "node_modules" in s.excludeGlobs
    check s.scanDepth == 2
    check s.schemaVersion == 2
    # First launch must not pre-select ~/code, the home directory, or anything
    # else: the user explicitly picks a workspace root.
    check s.root == ""

  test "fresh data dir starts with no workspace root and depth 2":
    let dir = getTempDir() / "knit-settings-fresh-test"
    removeDir(dir)
    createDir(dir)
    let prev = getEnv(EnvKnitDataDir)
    defer:
      if prev.len > 0: putEnv(EnvKnitDataDir, prev)
      else: delEnv(EnvKnitDataDir)
      removeDir(dir)
    putEnv(EnvKnitDataDir, dir)

    let s = loadSettings()
    check s.root == ""
    check s.scanDepth == 2
    check s.schemaVersion == 2
    check not fileExists(dir / "settings.json")

  test "extra roots persist, normalize and dedupe":
    let dir = getTempDir() / "knit-settings-extra-test"
    removeDir(dir)
    createDir(dir)
    let prev = getEnv(EnvKnitDataDir)
    defer:
      if prev.len > 0: putEnv(EnvKnitDataDir, prev)
      else: delEnv(EnvKnitDataDir)
      removeDir(dir)
    putEnv(EnvKnitDataDir, dir)

    var s = defaultSettings()
    s.extraRoots = @["/tmp/extra-a", "/tmp/extra-b"]
    saveSettings(s)
    check loadSettings().extraRoots == @["/tmp/extra-a", "/tmp/extra-b"]

    writeFile(dir / "settings.json",
              """{"schemaVersion":2,"extraRoots":["/tmp/a","/tmp/a","/tmp/b"]}""")
    check loadSettings().extraRoots == @["/tmp/a", "/tmp/b"]

  test "schemaVersion 1 migrates the old implicit depth 4 to 2":
    let dir = getTempDir() / "knit-settings-migrate-test"
    removeDir(dir)
    createDir(dir)
    let prev = getEnv(EnvKnitDataDir)
    defer:
      if prev.len > 0: putEnv(EnvKnitDataDir, prev)
      else: delEnv(EnvKnitDataDir)
      removeDir(dir)
    putEnv(EnvKnitDataDir, dir)

    writeFile(dir / "settings.json",
              """{"schemaVersion":1,"root":"/tmp/ws","scanDepth":4}""")
    let migrated = loadSettings()
    check migrated.schemaVersion == 2
    check migrated.scanDepth == 2
    check migrated.root == normalizePath("/tmp/ws")

    # Once schemaVersion is 2, an explicit depth 4 must be preserved.
    writeFile(dir / "settings.json",
              """{"schemaVersion":2,"root":"/tmp/ws","scanDepth":4}""")
    check loadSettings().scanDepth == 4

  test "resolveTerminalCommand honors configured shell and args":
    var s = defaultSettings()
    s.terminalShell = "pwsh.exe"
    s.terminalArgs = @["-NoLogo"]
    let custom = resolveTerminalCommand(s)
    check custom.command == "pwsh.exe"
    check custom.args == @["-NoLogo"]
    s.terminalShell = ""
    s.terminalArgs = @[]
    let fallback = resolveTerminalCommand(s)
    check fallback.command.len > 0

  test "decodeProcessOutput preserves valid UTF-8 and sanitizes invalid bytes":
    check isValidUtf8("你好 knit 🚀")
    check decodeProcessOutput("你好 knit 🚀") == "你好 knit 🚀"
    let bad = "err:\xFF\xFEend"
    check not isValidUtf8(bad)
    let cleaned = decodeProcessOutput(bad)
    check isValidUtf8(cleaned)
    check cleaned.startsWith("err:")
    check cleaned.endsWith("end")

  test "detectGitBinary finds git and honors KNIT_GIT override":
    let prev = getEnv(EnvKnitGit)
    defer:
      if prev.len > 0: putEnv(EnvKnitGit, prev)
      else: delEnv(EnvKnitGit)
    delEnv(EnvKnitGit)
    check detectGitBinary().len > 0
    putEnv(EnvKnitGit, "/nonexistent-knit-git-binary-12345")
    check detectGitBinary().len == 0

suite "P0 release polish (lang detection, stash pop, branch ops, identity)":
  test "detectRepoLang detects languages from project marker files":
    let root = getTempDir() / "knit-lang-detect-test"
    removeDir(root)
    createDir(root / "rs"); writeFile(root / "rs" / "Cargo.toml", "[package]\n")
    createDir(root / "go"); writeFile(root / "go" / "go.mod", "module demo\n")
    createDir(root / "ts"); writeFile(root / "ts" / "tsconfig.json", "{}\n")
    createDir(root / "py"); writeFile(root / "py" / "pyproject.toml", "[project]\n")
    createDir(root / "cs"); writeFile(root / "cs" / "App.csproj", "<Project/>\n")
    createDir(root / "nim"); writeFile(root / "nim" / "app.nimble", "version = \"0.1\"\n")
    createDir(root / "empty")
    check detectRepoLang(root / "rs") == "Rust"
    check detectRepoLang(root / "go") == "Go"
    check detectRepoLang(root / "ts") == "TS"
    check detectRepoLang(root / "py") == "Python"
    check detectRepoLang(root / "cs") == "C#"
    check detectRepoLang(root / "nim") == "Nim"
    check detectRepoLang(root / "empty") == "—"
    removeDir(root)

  test "stashPush and stashPop round-trip tracked and untracked files":
    let repo = makeRepo("p0-stash-pop")
    discard writeAndCommit(repo, "a.txt", "base\n", "init")
    writeFile(repo / "a.txt", "changed\n")
    writeFile(repo / "new.txt", "untracked\n")
    let pushed = stashPush(repo, "p0 test stash")
    check pushed.code == 0
    check not fileExists(repo / "new.txt")
    check readFile(repo / "a.txt") == "base\n"
    let popped = stashPop(repo, "stash@{0}")
    check popped.code == 0
    check fileExists(repo / "new.txt")
    check readFile(repo / "a.txt") == "changed\n"
    check stashList(repo).output.strip().len == 0

  test "renameBranch, rebaseOntoBranch, deleteRemoteBranch guard, and git identity":
    let repo = makeRepo("p0-branch-ops")
    discard writeAndCommit(repo, "a.txt", "1\n", "init")
    check createBranch(repo, "feat/old", "HEAD", checkout = true).code == 0
    discard writeAndCommit(repo, "b.txt", "feat\n", "feat commit")
    check renameBranch(repo, "feat/old", "feat/new").code == 0
    check renameBranch(repo, "main", "main2").code != 0   # protected branch refused
    check deleteRemoteBranch(repo, "origin/main").code != 0  # protected remote refused
    check checkoutBranch(repo, "main").code == 0
    discard writeAndCommit(repo, "c.txt", "main2\n", "main commit")
    check checkoutBranch(repo, "feat/new").code == 0
    check rebaseOntoBranch(repo, "main").code == 0
    check activeRepoOp(repo) == ""

    check setGitIdentity(repo, "Knit Tester", "tester@knit.local", globalScope = false).code == 0
    let id = getGitIdentity(repo)
    check id.name == "Knit Tester"
    check id.email == "tester@knit.local"

  test "activeRepoOp detects cherry-pick conflict and repoOpAction aborts cleanly":
    let repo = makeRepo("p0-op-state")
    discard writeAndCommit(repo, "f.txt", "line1\n", "base")
    check createBranch(repo, "side", "HEAD", checkout = true).code == 0
    let sideSha = writeAndCommit(repo, "f.txt", "side-change\n", "side")
    check checkoutBranch(repo, "main").code == 0
    discard writeAndCommit(repo, "f.txt", "main-change\n", "main")
    let cp = cherryPick(repo, sideSha)
    check cp.code != 0
    check activeRepoOp(repo) == "cherry-pick"
    check repoOpAction(repo, "cherry-pick", "abort").code == 0
    check activeRepoOp(repo) == ""

suite "P1 worktree hand discovery":
  test "scan discovers .knit/hands worktrees and detectWorktreeMeta resolves parent":
    let ws = getTempDir() / "knit-hands-scan-test"
    removeDir(ws)
    createDir(ws)
    defer: removeDir(ws)
    let mainRepo = ws / "app"
    createDir(mainRepo)
    check runGit(mainRepo, ["init", "-q", "-b", "main"]).code == 0
    check runGit(mainRepo, ["config", "user.name", "knit"]).code == 0
    check runGit(mainRepo, ["config", "user.email", "knit@local"]).code == 0
    discard writeAndCommit(mainRepo, "README.md", "hi\n", "init")

    let handDir = ws / ".knit" / "hands" / "app-h123456"
    createDir(handDir.parentDir)
    check addWorktree(mainRepo, handDir, "hand/test", "HEAD").code == 0
    let gd = gitDirOf(handDir)
    createDir(gd / "knit")
    writeFile(gd / "knit" / "hand.json", """{"handId":"h123456"}""")

    let meta = detectWorktreeMeta(handDir)
    # Compare by file identity: on Windows the temp dir can be an 8.3 short
    # path (RUNNER~1) while git records the long path (runneradmin).
    check sameFile(meta.worktreeOf, mainRepo)
    check meta.handId == "h123456"

    let scanned = scan(ws, @["node_modules"], depth = 4)
    var foundHand = false
    for r in scanned.repos:
      if r.path == normalizePath(handDir):
        foundHand = true
        check r.worktreeOf == normalizePath(mainRepo)
        check r.handId == "h123456"
    check foundHand

suite "terminal (PTY)":
  test "terminal output streams before the process exits":
    let dir = getTempDir() / "knit-terminal-stream-test"
    removeDir(dir)
    createDir(dir)
    let prev = getEnv(EnvKnitDataDir)
    defer:
      setEventObserver(nil)
      if prev.len > 0: putEnv(EnvKnitDataDir, prev)
      else: delEnv(EnvKnitDataDir)
      removeDir(dir)
    putEnv(EnvKnitDataDir, dir)

    when defined(windows):
      let shell = getEnv("COMSPEC", "cmd.exe")
      let shellArgs = @["/d", "/q", "/c", "echo ONE & ping -n 2 127.0.0.1 >nul & echo TWO"]
    else:
      let shell = "/bin/sh"
      let shellArgs = @["-c", "echo ONE; sleep 0.4; echo TWO"]
    writeFile(dir / "settings.json", $ %*{
      "schemaVersion": 2,
      "terminal": {"shell": shell, "args": shellArgs}})

    var observed: seq[tuple[name, payload: string, at: float]]
    proc observer(name, payload: string) {.nimcall, gcsafe.} =
      {.cast(gcsafe).}:
        observed.add (name, payload, epochTime())
    setEventObserver(observer)

    let repo = dir / "repo"
    createDir(repo)
    let res = runTerminal(repo, "stream-test", 80, 24)
    check res{"code"}.getInt(-1) == 0

    var firstOutput = 0.0
    var exitedAt = 0.0
    for item in observed:
      if item.name == "term:data" and "ONE" in base64.decode(
          parseJson(item.payload){"data"}.getStr("")) and firstOutput == 0.0:
        firstOutput = item.at
      if item.name == "term:exit":
        exitedAt = item.at
    check firstOutput > 0.0
    check exitedAt > 0.0
    # The first line must arrive well before the second line / process exit.
    check firstOutput < exitedAt - 0.15

  when not defined(windows):
    test "PTY accepts raw input, resize and EOF":
      let dir = getTempDir() / "knit-terminal-input-test"
      removeDir(dir)
      createDir(dir)
      let prev = getEnv(EnvKnitDataDir)
      defer:
        setEventObserver(nil)
        if prev.len > 0: putEnv(EnvKnitDataDir, prev)
        else: delEnv(EnvKnitDataDir)
        removeDir(dir)
      putEnv(EnvKnitDataDir, dir)
      writeFile(dir / "settings.json", $ %*{
        "schemaVersion": 2,
        "terminal": {"shell": "/bin/cat", "args": []}})

      var observed: seq[tuple[name, payload: string]]
      proc observer(name, payload: string) {.nimcall, gcsafe.} =
        {.cast(gcsafe).}:
          observed.add (name, payload)
      setEventObserver(observer)

      let repo = dir / "repo"
      createDir(repo)
      var finished: Atomic[bool]
      proc runner() {.thread.} =
        {.cast(gcsafe).}:
          discard runTerminal(repo, "pty-input-test", 100, 30)
          finished.store(true)
      var th: Thread[void]
      createThread(th, runner)

      var wrote = false
      for _ in 0 ..< 100:
        if writeSession("pty-input-test", "PTY_INPUT_OK\n"):
          wrote = true
          break
        sleep(40)
      check wrote
      check resizeSession("pty-input-test", 120, 40)
      sleep(150)
      discard writeSession("pty-input-test", "\x04")  # EOT ends `cat`
      for _ in 0 ..< 100:
        if finished.load():
          break
        sleep(40)
      if not finished.load():
        discard stopSession("pty-input-test")
      joinThread(th)
      check finished.load()

      var output = ""
      for item in observed:
        if item.name == "term:data":
          output.add base64.decode(parseJson(item.payload){"data"}.getStr(""))
      check "PTY_INPUT_OK" in output

suite "logger redaction & rotation":
  test "redacts repo paths and tokens and rotates files":
    let dir = getTempDir() / "knit-log-test"
    removeDir(dir)
    createDir(dir)
    putEnv("KNIT_DATA_DIR", dir)
    let secretPath = "/Users/secret/private-repo"
    writeLog(llError, "test", "failed on " & secretPath & " with ghp_superSecretToken123",
             [secretPath], maxBytes = 120)
    let text = readFile(logPath())
    check secretPath notin text
    check "ghp_superSecretToken123" notin text
    check "ghp_[REDACTED]" in text
    check "path#" in text
    # Trigger rotation
    writeLog(llError, "test", "second entry to rotate log file cleanly", maxBytes = 60)
    writeLog(llError, "test", "third entry after rotation", maxBytes = 60)
    check fileExists(logPath() & ".1")
    removeDir(dir)
