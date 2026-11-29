{.used.}
## Verification suite for Knit's Nimi v0.6.0 host foundation:
## - Pure-Nim FIPS 180-4 SHA-1 & `repoId` compatibility
## - Real-time `events.nim` -> `pageevents` delivery without `pollEvents`
## - `IpcCallContext` cancellation across 8-way `statusBatch` / `Repo.status`
## - Zero-extraction `embedAssets` + `newMemoryFileServer` + `/blobs` mount
## - `--mm:atomicArc --threads:on` multi-threaded IPC stress test
## - Portable mode & crash-log redaction via `nimi/paths` and `nimi/log`

import std/[atomics, json, locks, os, strutils, unittest]

import nimi

import ../src/knit/[events, logger, services, types]
import ./fixtures

var
  obsLock: Lock
  observedNames: seq[string]
initLock(obsLock)

proc recordObserved(name, payload: string) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    acquire(obsLock)
    observedNames.add name & ":" & payload
    release(obsLock)

type
  StressWorkerArg = object
    repoPtr: cstring
    repoLen: int
    iterations: int
    failures: ptr Atomic[int]

proc stressWorker(arg: StressWorkerArg) {.thread.} =
  var repo = newString(arg.repoLen)
  if arg.repoLen > 0:
    copyMem(addr repo[0], arg.repoPtr, arg.repoLen)
  {.cast(gcsafe).}:
    let statusFn = backgroundWork("Repo.status")
    let logFn = backgroundWork("Log.list")
    let diffFn = backgroundWork("Diff.commit")
    let consoleFn = backgroundWork("Git.console")
    for i in 0 ..< arg.iterations:
      let ctx = newIpcCallContext(cast[ptr Atomic[bool]](nil))
      let stRaw = statusFn($ %*[ $(%*{"paths": [repo]}) ], ctx)
      let lgRaw = logFn($ %*[ $(%*{"path": repo, "limit": 10}) ], ctx)
      let lgNode = parseJson(lgRaw)
      if not parseJson(stRaw){"ok"}.getBool(false) or not lgNode{"ok"}.getBool(false):
        discard arg.failures[].fetchAdd(1)
        continue
      let commits = lgNode["data"]["commits"]
      if commits.len > 0:
        let h = commits[0]{"hash"}.getStr("")
        let dfRaw = diffFn($ %*[ $(%*{"path": repo, "hash": h, "file": "stress.txt"}) ], ctx)
        if not parseJson(dfRaw){"ok"}.getBool(false):
          discard arg.failures[].fetchAdd(1)
      let csRaw = consoleFn($ %*["{}"], ctx)
      if not parseJson(csRaw){"ok"}.getBool(false):
        discard arg.failures[].fetchAdd(1)

suite "Nimi v0.2.0 host upgrade":
  test "sha1Hex matches FIPS 180-4 vectors and preserves repoId":
    check sha1Hex("") == "da39a3ee5e6b4b0d3255bfef95601890afd80709"
    check sha1Hex("abc") == "a9993e364706816aba3e25717850c26c9cd0d89d"
    check sha1Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") ==
          "84983e441c3bd26ebaae4aa1f95129e5e54670f1"
    check repoId("/tmp/knit-sample").len == 12

  test "real-time host events deliver through Nimi pageevents without polling":
    acquire(obsLock)
    observedNames = @[]
    release(obsLock)
    setEventObserver(recordObserved)

    var delivered: seq[(string, string)]
    let onEv = proc(winId: uint64, name, payloadJson: string) =
      delivered.add (name, payloadJson)
    let onCh = proc(winId: uint64, callId: int64, chunkJson: string) =
      discard
    setPageDeliveryHooks(onEv, onCh)
    enableHostEvents(true)
    defer:
      enableHostEvents(false)
      setEventObserver(nil)
      setPageDeliveryHooks(nil, nil)

    emitEvent("repo:changed", %*{"path": "/tmp/demo"})
    let repo = makeRepo("upgrade-events")
    discard writeAndCommit(repo, "e.txt", "event\n", "init event")
    drainPageEvents()

    acquire(obsLock)
    let obsSnap = observedNames
    release(obsLock)
    check obsSnap.len >= 2
    var sawChanged = false
    var sawGitCmd = false
    for (name, payload) in delivered:
      if name == "repo:changed" and "/tmp/demo" in payload:
        sawChanged = true
      if name == "git:command" and "git " in payload:
        sawGitCmd = true
    check sawChanged
    check sawGitCmd
    removeDir(repo)

  test "IpcCallContext cancellation aborts Repo.status and statusBatch":
    if backgroundWork("Repo.status") == nil:
      registerKnitServices()
    var paths: seq[string]
    for i in 0 ..< 4:
      let r = makeRepo("cancel-" & $i)
      discard writeAndCommit(r, "c.txt", $i & "\n", "c" & $i)
      paths.add r

    var cancelAtomic: Atomic[bool]
    cancelAtomic.store(true)
    let cancelledCtx = newIpcCallContext(addr cancelAtomic)
    check statusBatch(paths, callCtx = cancelledCtx).len == 0

    let statusFn = backgroundWork("Repo.status")
    let raw = statusFn($ %*[ $(%*{"paths": paths}) ], cancelledCtx)
    let resp = parseJson(raw)
    check resp{"ok"}.getBool(true) == false
    check resp["error"]{"kind"}.getStr("") == "timeout"

    for r in paths:
      removeDir(r)

  test "embedAssets memory VFS + /blobs mount serves frontend and large diffs":
    const Assets = embedAssets("../web/dist")
    check Assets.len >= 3
    let fs = newMemoryFileServer(Assets, "nimi")
    let idx = fs.serve("/index.html")
    check idx.status == 200
    check idx.mime == "text/html"
    check "<div id=\"app\"></div>" in idx.data

    let js = fs.serve("/main.js")
    check js.status == 200
    check js.mime == "text/javascript"
    check js.data.len > 1000

    let css = fs.serve("/styles/app.css")
    check css.status == 200
    check css.mime == "text/css"

    check fs.serve("/../../etc/passwd").status == 404

    let blobDir = getTempDir() / "knit-vfs-blobs"
    removeDir(blobDir)
    createDir(blobDir)
    writeFile(blobDir / "b12345678.json", "{\"path\":\"big.txt\",\"hunks\":[]}")
    fs.mount("/blobs", blobDir)
    let blob = fs.serve("/blobs/b12345678.json")
    check blob.status == 200
    check blob.mime == "application/json"
    check "\"big.txt\"" in blob.data
    removeDir(blobDir)

  test "atomicArc multi-threaded IPC stress test has zero failures":
    if backgroundWork("Repo.status") == nil:
      registerKnitServices()
    let repo = makeRepo("arc-stress")
    discard writeAndCommit(repo, "stress.txt", "line 1\nline 2\n", "init stress")
    discard writeAndCommit(repo, "stress.txt", "line 1\nline 2 updated\nline 3\n", "update stress")

    var failures: Atomic[int]
    failures.store(0)
    var threads: array[4, Thread[StressWorkerArg]]
    for i in 0 ..< threads.len:
      createThread(threads[i], stressWorker, StressWorkerArg(
        repoPtr: repo.cstring,
        repoLen: repo.len,
        iterations: 20,
        failures: addr failures,
      ))
    for i in 0 ..< threads.len:
      joinThread(threads[i])
    check failures.load() == 0
    removeDir(repo)

  test "crash log redacts secret tokens via nimi/log":
    let prev = getEnv("KNIT_DATA_DIR")
    let tmpData = getTempDir() / "knit-crash-redact-test"
    removeDir(tmpData)
    createDir(tmpData)
    putEnv("KNIT_DATA_DIR", tmpData)
    defer:
      putEnv("KNIT_DATA_DIR", prev)
      removeDir(tmpData)

    let path = writeKnitCrashLog("boot", "fatal auth token ghp_verySecret987654321")
    check fileExists(path)
    let text = readFile(path)
    check "ghp_verySecret987654321" notin text
    check "ghp_[REDACTED]" in text
