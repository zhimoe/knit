{.used.}
## In-process native Git reader (loose + pack v2, log/files/diff/refs).

import std/[algorithm, os, sequtils, strutils, unittest]

import ../src/knit/[diff, gitnative, gitops, types]
import ./fixtures

proc run(repo: string, args: openArray[string]) =
  let res = runGit(repo, args)
  if res.code != 0:
    raise newException(IOError, "git " & args.join(" ") & " failed: " & res.error)

suite "native git reader":
  test "packed repository: log, refs, pagination and diff match CLI":
    let repo = makeRepo("native-packed")
    let c1 = writeAndCommit(repo, "a.txt", "one\ntwo\nthree\n", "first")
    discard writeAndCommit(repo, "a.txt", "one\nTWO\nthree\nfour\n", "second")
    discard writeAndCommit(repo, "b.txt", "beta\n", "add b")
    run(repo, ["tag", "-a", "v1.0", "-m", "release one", c1])
    run(repo, ["tag", "light", c1])
    # Rename + edit, then an exact rename, then a merge commit.
    run(repo, ["mv", "b.txt", "renamed.txt"])
    discard writeAndCommit(repo, "renamed.txt", "beta\nmore\n", "rename b")
    run(repo, ["mv", "a.txt", "a-renamed.txt"])
    discard commitAll(repo, "exact rename")
    run(repo, ["checkout", "-q", "-b", "side"])
    discard writeAndCommit(repo, "side.txt", "side\n", "side work")
    run(repo, ["checkout", "-q", "main"])
    discard writeAndCommit(repo, "main.txt", "main\n", "main work")
    let merge = runGit(repo, ["merge", "--no-ff", "-m", "merge side", "side"])
    check merge.code == 0
    # Pack everything so the native reader exercises pack index + deltas.
    run(repo, ["gc", "-q", "--aggressive"])
    check dirExists(repo / ".git" / "objects" / "pack")

    # log fields, refs and order match the CLI on the same packed history.
    let native = logPageNative(repo, 50)
    check native.ok
    let cli = logOfCli(repo, 50)
    check native.commits.len == cli.len
    for i in 0 ..< cli.len:
      let a = native.commits[i]
      let b = cli[i]
      check a.hash == b.hash
      check a.parents == b.parents
      check a.authorName == b.authorName
      check a.authorEmail == b.authorEmail
      check a.committedAt == b.committedAt
      check a.subject == b.subject
      check a.body == b.body
      check a.refs == b.refs

    # Cursor pagination.
    let p1 = logPage(repo, 2)
    check p1.commits.len == 2
    check p1.hasMore
    let p2 = logPage(repo, 2, cursor = p1.nextCursor)
    check p2.commits.len == 2
    check p2.commits[0].hash == cli[2].hash
    check p2.commits[1].hash == cli[3].hash

    # Branch filter and all-branches walk.
    let mainOnly = logPageNative(repo, 50, branch = "main")
    check mainOnly.ok
    check mainOnly.commits.len == cli.len
    let allNative = logPageNative(repo, 50, allBranches = true)
    check allNative.ok
    let allCli = logOfCli(repo, 50, allBranches = true)
    var nativeHashes = allNative.commits.mapIt(it.hash)
    var cliHashes = allCli.mapIt(it.hash)
    nativeHashes.sort()
    cliHashes.sort()
    check nativeHashes == cliHashes

    # commitFiles on the exact-rename commit stays in-process (no CLI fallback)
    # and matches git's name status + stats.
    var exactRenameCommit = ""
    for c in cli:
      if c.subject == "exact rename":
        exactRenameCommit = c.hash
    check exactRenameCommit.len == 40
    let cfNative = commitFilesNative(repo, exactRenameCommit)
    check cfNative.ok
    check cfNative.files == commitFilesCli(repo, exactRenameCommit)
    check cfNative.files.len == 1
    check cfNative.files[0].status == "R"
    check cfNative.files[0].oldPath == "a.txt"
    check cfNative.files[0].path == "a-renamed.txt"

    # Merge commit compares against its first parent.
    let mergeHash = runGit(repo, ["rev-parse", "HEAD"]).output.strip()
    let mergeNative = commitFilesNative(repo, mergeHash)
    check mergeNative.ok
    check mergeNative.files == commitFilesCli(repo, mergeHash)
    check mergeNative.files.len == 1
    check mergeNative.files[0].path == "side.txt"

    # Single-file diff parity for a modified file and an exact rename.
    let head = logOfCli(repo, 1)[0].hash
    let file = commitFilesCli(repo, head)[0]
    let dn = diffOfCommitNative(repo, head, file.path, oldPathHint = file.oldPath)
    check dn.ok
    check dn.diff.status == file.status
    let dc = diffOfCommitCli(repo, head, file.path)
    check dn.diff.additions == dc.additions
    check dn.diff.deletions == dc.deletions
    check dn.diff.hunks.len == dc.hunks.len

  test "image blob preview reads commit trees in-process":
    let repo = makeRepo("native-image-blob")
    discard writeAndCommit(repo, "note.txt", "hello\n", "init")
    let rev = blobAtRevNative(repo, "HEAD", "note.txt", 1024)
    check rev.ok
    check rev.found
    check rev.data == "hello\n"
    let missing = blobAtRevNative(repo, "HEAD", "missing.txt", 1024)
    check missing.ok
    check not missing.found
