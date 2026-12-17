{.used.}
## End-to-end IPC work procs: the exact JSON strings the page sends/gets,
## including the large-diff chunk protocol. No window is created.

import std/[atomics, json, os, strutils, unittest]

import nimi

import ../src/knit/[gitops, services]
import ./fixtures

var registered = false

when not defined(windows):
  import std/[base64, locks, tables]
  import ../src/knit/events

  var termObsLock: Lock
  var termOutputs: Table[string, string]
  var termExited: Table[string, bool]
  initLock(termObsLock)

  proc termObserver(name, payload: string) {.nimcall, gcsafe.} =
    {.cast(gcsafe).}:
      if name != "term:data" and name != "term:exit":
        return
      let obj = parseJson(payload)
      let sessionId = obj{"sessionId"}.getStr("")
      if sessionId.len == 0:
        return
      acquire(termObsLock)
      if name == "term:data":
        termOutputs[sessionId] = termOutputs.getOrDefault(sessionId) &
          base64.decode(obj{"data"}.getStr(""))
      else:
        termExited[sessionId] = true
      release(termObsLock)

proc setup() =
  if registered:
    return
  registered = true
  putEnv("KNIT_DATA_DIR", getTempDir() / "knit-ipc-data")
  removeDir(getTempDir() / "knit-ipc-data")
  registerKnitServices()

proc call(name: string, args: JsonNode): JsonNode =
  setup()
  let work = backgroundWork(name)
  check work != nil
  let wire = $ %*[ $args ]            # nimi packs the JSON-string argument
  let raw = work(wire, newIpcCallContext(cast[ptr Atomic[bool]](nil)))
  result = parseJson(raw)
  check result{"ok"}.getBool(false)

proc data(name: string, args: JsonNode): JsonNode =
  call(name, args)["data"]

suite "IPC: read path":
  test "scan → cached → status → log → files → diff":
    setup()
    let repo = makeRepo("ipc-read")
    discard writeAndCommit(repo, "a.txt", "one\ntwo\n", "init")
    writeFile(repo / "a.txt", "one\nTWO\nthree\n")
    let hash = commitAll(repo, "second")

    let scan = data("Repo.scan", %*{"root": repo.parentDir,
      "excludeGlobs": @["node_modules"], "scanDepth": 2})
    check scan{"repos"}.len >= 1

    let cached = data("Repo.cached", %*{"root": repo.parentDir})
    check cached.len >= 1

    let status = data("Repo.status", %*{"paths": [repo]})
    check status{"repos"}.len == 1
    check status["repos"][0]{"branch"}.getStr("") == "main"

    let log = data("Log.list", %*{"path": repo, "limit": 50})
    check log{"commits"}.len == 2
    check log["commits"][0]{"hash"}.getStr("") == hash

    let files = data("Log.files", %*{"path": repo, "hash": hash})
    check files.len == 1
    check files[0]{"path"}.getStr("") == "a.txt"
    check files[0]{"additions"}.getInt() == 2

    let d = data("Diff.commit", %*{"path": repo, "hash": hash,
                                   "file": "a.txt", "contextLines": 3})
    check d{"diff"}{"hunks"}.len >= 1
    let row = d["diff"]["hunks"][0]["rows"][1]
    check row{"t"}.getStr("") in ["add", "del", "ctx"]

  test "cached hides an index built with a different scan depth":
    setup()
    let repo = makeRepo("ipc-cache-depth")
    discard writeAndCommit(repo, "a.txt", "hi\n", "init")
    # Settings default to depth 2; an index built at depth 4 is stale.
    discard data("Repo.scan", %*{"root": repo.parentDir,
      "excludeGlobs": @["node_modules"], "scanDepth": 4})
    check data("Repo.cached", %*{"root": repo.parentDir}).len == 0
    discard data("Repo.scan", %*{"root": repo.parentDir,
      "excludeGlobs": @["node_modules"], "scanDepth": 2})
    check data("Repo.cached", %*{"root": repo.parentDir}).len >= 1

  test "light commit files, deferred stats and response cache invalidation":
    setup()
    let repo = makeRepo("ipc-light-stats")
    discard writeAndCommit(repo, "a.txt", "1\n2\n", "c1")
    let hash = writeAndCommit(repo, "a.txt", "1\n2\n3\n", "c2")
    let light = data("Log.files", %*{"path": repo, "hash": hash, "light": true})
    check light.len == 1
    check light[0]{"path"}.getStr("") == "a.txt"
    check light[0]{"additions"}.getInt(0) == -1
    let stats = data("Log.fileStats", %*{"path": repo, "hash": hash})
    check stats.len == 1
    check stats[0]{"additions"}.getInt() == 1
    check stats[0]{"deletions"}.getInt() == 0
    let log1 = data("Log.list", %*{"path": repo, "limit": 10})
    check log1{"commits"}[0]{"hash"}.getStr("") == hash
    # Cached response is returned for the same refs state.
    let log1b = data("Log.list", %*{"path": repo, "limit": 10})
    check log1b{"commits"}[0]{"hash"}.getStr("") == hash
    # A new commit changes HEAD/ref fingerprint and invalidates the cache.
    let hash2 = writeAndCommit(repo, "a.txt", "1\n2\n3\n4\n", "c3")
    let log2 = data("Log.list", %*{"path": repo, "limit": 10})
    check log2{"commits"}[0]{"hash"}.getStr("") == hash2
    check log2{"commits"}.len == 3

  test "scan includes a manually added repo root":
    setup()
    let repo = makeRepo("ipc-extra-root")
    discard writeAndCommit(repo, "a.txt", "hi\n", "init")
    let scan = data("Repo.scan", %*{"root": "", "extraRoots": [repo],
      "excludeGlobs": @["node_modules"], "scanDepth": 2})
    check scan{"repos"}.len == 1
    check scan["repos"][0]{"name"}.getStr("") == "ipc-extra-root"

suite "IPC: write path + cache refresh":
  test "changes → stage → commit → status":
    setup()
    let repo = makeRepo("ipc-write")
    discard writeAndCommit(repo, "a.txt", "one\n", "init")
    writeFile(repo / "a.txt", "two\n")

    let changes = data("Repo.changes", %*{"path": repo})
    var unstaged = 0
    for f in changes{"files"}:
      if f{"group"}.getStr("") == "unstaged":
        inc unstaged
    check unstaged == 1

    discard data("Stage.files", %*{"path": repo, "files": ["a.txt"], "staged": true})
    let after = data("Repo.changes", %*{"path": repo})
    var staged = 0
    for f in after{"files"}:
      if f{"group"}.getStr("") == "staged":
        inc staged
    check staged == 1

    let commit = data("Commit.create", %*{"path": repo, "message": "feat(ipc): test",
                                          "amend": false, "push": false})
    check commit{"hash"}.getStr("").len == 40
    let log = data("Log.list", %*{"path": repo, "limit": 5})
    check log["commits"][0]{"subject"}.getStr("") == "feat(ipc): test"

  test "Commit.revert finishes the revert commit":
    setup()
    let repo = makeRepo("ipc-revert")
    discard writeAndCommit(repo, "a.txt", "v1\n", "c1")
    discard writeAndCommit(repo, "a.txt", "v2\n", "c2")
    let before = runGit(repo, ["rev-list", "--count", "HEAD"]).output.strip()
    discard data("Commit.revert", %*{"path": repo, "hash": headOf(repo)})
    let after = runGit(repo, ["rev-list", "--count", "HEAD"]).output.strip()
    check after == $(parseInt(before) + 1)
    let subject = runGit(repo, ["log", "-1", "--format=%s"]).output.strip()
    check subject.startsWith("Revert ")
    check not fileExists(repo / ".git" / "REVERT_HEAD")

  test "Commit.patch exports into the repo Shelf":
    setup()
    let repo = makeRepo("ipc-patch-shelf")
    discard writeAndCommit(repo, "a.txt", "v1\n", "init")
    discard writeAndCommit(repo, "a.txt", "v2\n", "edit")
    let patch = data("Commit.patch", %*{"path": repo, "hash": headOf(repo)})
    let file = patch{"file"}.getStr("")
    check file.len > 0
    check fileExists(file)
    check "knit/shelf" in file.replace('\\', '/')
    let items = data("Shelf.list", %*{"path": repo})
    var found = false
    for item in items:
      if item{"kind"}.getStr("") == "patch" and item{"path"}.getStr("").endsWith(".patch"):
        found = true
    check found

  test "Shelf lists discard snapshots and can restore them":
    setup()
    let repo = makeRepo("ipc-snapshot-shelf")
    discard writeAndCommit(repo, "a.txt", "clean\n", "init")
    writeFile(repo / "a.txt", "precious change\n")
    discard data("Stage.discard", %*{"path": repo, "files": ["a.txt"]})
    check readFile(repo / "a.txt") == "clean\n"

    let items = data("Shelf.list", %*{"path": repo})
    var snapshotId = ""
    for item in items:
      if item{"kind"}.getStr("") == "snapshot":
        snapshotId = item{"id"}.getStr("")
    check snapshotId.startsWith("refs/knit/snapshots/")
    let stat = data("Shelf.stat", %*{"path": repo, "id": snapshotId})
    check stat{"text"}.getStr("").len > 0
    discard data("Shelf.apply", %*{"path": repo, "id": snapshotId, "pop": false})
    check readFile(repo / "a.txt") == "precious change\n"

suite "IPC: large diff chunk protocol":
  test "a diff above 240 KB returns a token and reassembles":
    setup()
    let repo = makeRepo("ipc-large")
    var big = ""
    for i in 0 ..< 4000:
      big.add "line " & $i & " ........................................\n"
    discard writeAndCommit(repo, "big.txt", big, "init")
    var next = ""
    for i in 0 ..< 4000:
      next.add "line " & $i & " ........................................  modified\n"
    writeFile(repo / "big.txt", next)
    discard commitAll(repo, "mass edit")
    let hash = headOf(repo)
    let d = data("Diff.commit", %*{"path": repo, "hash": hash,
                                   "file": "big.txt", "contextLines": 0})
    let diffNode = d["diff"]
    check diffNode{"truncated"}.getBool(false)
    check diffNode{"token"}.getStr("").startsWith("b")
    let chunks = diffNode{"chunks"}.getInt()
    check chunks >= 1
    var text = ""
    for i in 0 ..< chunks:
      let part = data("Diff.chunk", %*{"token": diffNode{"token"}.getStr(""),
                                        "index": i})
      text.add part{"chunk"}.getStr("")
    let full = parseJson(text)
    check full{"hunks"}.len == 1
    check full{"path"}.getStr("") == "big.txt"

  test "oversized first line keeps token and splits UTF-8 safely":
    setup()
    let repo = makeRepo("ipc-long-line")
    discard writeAndCommit(repo, "base", "base", "init")
    let line = repeat("中🚀", 50000)
    let hash = writeAndCommit(repo, "big.txt", line & "\n", "new")
    let diff = data("Diff.commit", %*{"path": repo, "hash": hash,
      "file": "big.txt", "contextLines": 0})["diff"]
    check diff{"truncated"}.getBool()
    check diff{"preview", "hunks"}.len == 0
    var text = ""
    for i in 0 ..< diff{"chunks"}.getInt():
      let part = data("Diff.chunk", %*{"token": diff{"token"}.getStr(), "index": i})
      check part{"count"}.getInt() == diff{"chunks"}.getInt()
      text.add part{"chunk"}.getStr()
    check parseJson(text)["hunks"][0]["rows"][0]["text"].getStr() == line

suite "IPC: merge":
  test "state exposes stages and resolve clears the index conflict":
    setup()
    let repo = makeRepo("ipc-merge")
    discard writeAndCommit(repo, "cfg.txt", "a\n", "init")
    discard runGit(repo, ["checkout", "-q", "-b", "side"])
    writeFile(repo / "cfg.txt", "theirs\n")
    discard commitAll(repo, "side")
    discard runGit(repo, ["checkout", "-q", "-"])
    writeFile(repo / "cfg.txt", "ours\n")
    discard commitAll(repo, "ours")
    discard runGit(repo, ["merge", "side"])

    let state = data("Merge.state", %*{"path": repo, "file": "cfg.txt"})
    check "ours" in state{"ours"}.getStr("")
    check "theirs" in state{"theirs"}.getStr("")
    check state{"blocks"}.len >= 1
    discard data("Merge.resolve", %*{"path": repo, "file": "cfg.txt",
                                     "resolved": "resolved\n"})
    let unmerged = runGit(repo, ["diff", "--name-only", "--diff-filter=U"])
    check unmerged.output.strip().len == 0

suite "IPC: rebase state":
  test "Repo.changes exposes an in-progress rebase and its files":
    setup()
    let repo = makeRepo("ipc-rebase-state")
    let base = writeAndCommit(repo, "x.txt", "base\n", "base")
    let c1 = writeAndCommit(repo, "x.txt", "one\n", "c1")
    discard writeAndCommit(repo, "x.txt", "two\n", "c2")
    let rebase = runGit(repo, ["rebase", "--onto", base, c1])
    check rebase.code != 0
    let changes = data("Repo.changes", %*{"path": repo})
    check changes{"rebaseInProgress"}.getBool(false)
    check changes{"opState"}.getStr("") == ""
    var conflicts = 0
    for f in changes{"files"}:
      if f{"conflict"}.getBool(false):
        inc conflicts
    check conflicts >= 1
    discard runGit(repo, ["rebase", "--abort"])

suite "IPC: console":
  test "console ring returns commands":
    setup()
    let repo = makeRepo("ipc-console")
    discard writeAndCommit(repo, "a.txt", "x\n", "init")
    discard data("Log.list", %*{"path": repo, "limit": 5})
    let console = data("Git.console", %*{})
    check console{"commands"}.len >= 1
    check console["commands"][0]{"cmd"}.getStr("").startsWith("git ")

suite "IPC: terminal":
  test "Term.start runs the configured shell in the repo":
    setup()
    let repo = makeRepo("ipc-term")
    discard writeAndCommit(repo, "a.txt", "x\n", "init")
    let dataDir = getTempDir() / "knit-ipc-data"
    when defined(windows):
      let shell = getEnv("COMSPEC", "cmd.exe")
      let shellArgs = @["/d", "/q", "/c", "echo TERM_IPC_OK"]
    else:
      let shell = "/bin/sh"
      let shellArgs = @["-c", "echo TERM_IPC_OK"]
    writeFile(dataDir / "settings.json", $ %*{
      "schemaVersion": 2,
      "terminal": {"shell": shell, "args": shellArgs}})
    let res = data("Term.start", %*{"path": repo, "sessionId": "term-ipc-test"})
    check res{"code"}.getInt(-1) == 0

  when not defined(windows):
    test "two sessions stream and stop independently":
      setup()
      let repo = makeRepo("ipc-term-multi")
      discard writeAndCommit(repo, "a.txt", "x\n", "init")
      writeFile(getTempDir() / "knit-ipc-data" / "settings.json", $ %*{
        "schemaVersion": 2,
        "terminal": {"shell": "/bin/cat", "args": []}})
      acquire(termObsLock)
      termOutputs.clear()
      termExited.clear()
      release(termObsLock)
      setEventObserver(termObserver)
      defer: setEventObserver(nil)

      let startedA = data("Term.start", %*{"path": repo,
        "sessionId": "term-multi-a", "cols": 80, "rows": 24})
      let startedB = data("Term.start", %*{"path": repo,
        "sessionId": "term-multi-b", "cols": 100, "rows": 30})
      check startedA{"code"}.getInt(-1) == 0
      check startedB{"code"}.getInt(-1) == 0

      discard data("Term.write", %*{"sessionId": "term-multi-a",
        "data": base64.encode("ALPHA_MARK\n")})
      discard data("Term.write", %*{"sessionId": "term-multi-b",
        "data": base64.encode("BRAVO_MARK\n")})
      check data("Term.resize", %*{"sessionId": "term-multi-a",
        "cols": 120, "rows": 40}){"ok"}.getBool(false)

      var textA, textB: string
      for _ in 0 ..< 100:
        acquire(termObsLock)
        textA = termOutputs.getOrDefault("term-multi-a")
        textB = termOutputs.getOrDefault("term-multi-b")
        release(termObsLock)
        if "ALPHA_MARK" in textA and "BRAVO_MARK" in textB:
          break
        sleep(20)
      check "ALPHA_MARK" in textA
      check "BRAVO_MARK" notin textA
      check "BRAVO_MARK" in textB
      check "ALPHA_MARK" notin textB

      # Closing one tab must not disturb the other session.
      discard data("Term.stop", %*{"sessionId": "term-multi-a"})
      var exitedA = false
      for _ in 0 ..< 100:
        acquire(termObsLock)
        exitedA = termExited.getOrDefault("term-multi-a")
        release(termObsLock)
        if exitedA:
          break
        sleep(20)
      check exitedA

      discard data("Term.write", %*{"sessionId": "term-multi-b",
        "data": base64.encode("BRAVO_STILL\n")})
      var textBAfter = ""
      for _ in 0 ..< 100:
        acquire(termObsLock)
        textBAfter = termOutputs.getOrDefault("term-multi-b")
        release(termObsLock)
        if "BRAVO_STILL" in textBAfter:
          break
        sleep(20)
      check "BRAVO_STILL" in textBAfter

      discard data("Term.stop", %*{"sessionId": "term-multi-b"})
      var exitedB = false
      for _ in 0 ..< 100:
        acquire(termObsLock)
        exitedB = termExited.getOrDefault("term-multi-b")
        release(termObsLock)
        if exitedB:
          break
        sleep(20)
      check exitedB

suite "IPC: worktree + blame":
  test "Worktree.add/list/remove/prune and Blame.file work end-to-end":
    setup()
    let repo = makeRepo("ipc-wt-blame")
    let h1 = writeAndCommit(repo, "app.nim", "echo 1\necho 2\n", "init app")
    let h2 = writeAndCommit(repo, "app.nim", "echo 1\necho 22\necho 3\n", "edit app")

    let blame = data("Blame.file", %*{"path": repo, "file": "app.nim"})
    check blame{"lines"}.len == 3
    check blame["lines"][0]{"hash"}.getStr("") == h1
    check blame["lines"][1]{"hash"}.getStr("") == h2
    check blame["lines"][2]{"hash"}.getStr("") == h2

    let wtDir = getTempDir() / "knit-test" / "wt-hand-1"
    removeDir(wtDir)
    let added = data("Worktree.add", %*{"path": repo, "branch": "hand/test-1",
                                        "startPoint": "HEAD", "dir": wtDir})
    check added{"handId"}.getStr("").startsWith("h")
    check dirExists(wtDir)

    let listed = data("Worktree.list", %*{"path": repo})
    check listed{"worktrees"}.len == 2
    discard data("Worktree.remove", %*{"path": repo, "worktreePath": wtDir})
    discard data("Worktree.prune", %*{"path": repo})
    let after = data("Worktree.list", %*{"path": repo})
    check after{"worktrees"}.len == 1
