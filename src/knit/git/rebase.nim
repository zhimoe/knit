## Interactive rebase (`git rebase -i`) plan, state inspection, and editor script runner.

import std/[os, strutils, tables]

import ./[runner, read_cli, write_cli]

# --- interactive rebase (docs/04 §4, docs/07 M5.1) -------------------------

type
  RebaseTodoItem* = object
    action*: string        ## pick | reword | edit | squash | fixup | drop
    hash*: string
    shortHash*: string
    subject*: string
    author*: string
    message*: string       ## custom commit message for reword / squash

  RebaseStateInfo* = object
    inProgress*: bool
    headName*: string
    msgNum*: int
    endNum*: int
    onto*: string
    conflicts*: seq[string]

proc rebasePlan*(repoPath, onto: string): seq[RebaseTodoItem] =
  ## List commits in oldest-first order (the exact order git rebase -i uses).
  # `git rebase -i` (without --rebase-merges) cannot replay merge commits;
  # listing them would make the generated todo fail with "'pick' does not
  # accept merge commits". Follow git's default and skip merges.
  var args = @["-c", "i18n.logOutputEncoding=UTF-8",
               "log", "--reverse", "--no-merges", "-z", "--no-color",
               "--format=%H%x1f%an%x1f%s"]
  if onto.len > 0 and onto != "--root":
    args.add(onto & "..HEAD")
  let res = runGit(repoPath, args, timeoutMs = 30_000)
  if res.code != 0:
    return @[]
  for rec in res.output.split('\0'):
    if rec.len == 0:
      continue
    let f = rec.split('\x1f')
    if f.len < 3:
      continue
    let h = f[0].strip()
    if h.len < 7:
      continue
    result.add RebaseTodoItem(
      action: "pick",
      hash: h,
      shortHash: h[0 ..< 7],
      author: f[1],
      subject: f[2],
    )

proc rebaseState*(repoPath: string): RebaseStateInfo =
  ## Inspect `.git/rebase-merge` / `.git/rebase-apply` (docs/04 §4).
  let gd = gitDirOf(repoPath)
  if gd.len == 0:
    return
  let mergeDir = gd / "rebase-merge"
  let applyDir = gd / "rebase-apply"
  let activeDir = if dirExists(mergeDir): mergeDir
                  elif dirExists(applyDir): applyDir
                  else: ""
  if activeDir.len == 0:
    return
  result.inProgress = true
  proc readField(name: string): string =
    let p = activeDir / name
    if fileExists(p):
      try: return readFile(p).strip()
      except CatchableError: return ""
  result.headName = readField("head-name")
  if result.headName.startsWith("refs/heads/"):
    result.headName = result.headName["refs/heads/".len .. ^1]
  result.onto = readField("onto")
  if result.onto.len >= 7:
    result.onto = result.onto[0 ..< 7]
  try: result.msgNum = parseInt(readField("msgnum"))
  except ValueError: discard
  try: result.endNum = parseInt(readField("end"))
  except ValueError: discard
  result.conflicts = mergeConflicts(repoPath)

proc makeEditorScript(dir, name, body: string): string =
  ## Git (including Git for Windows via MSYS2 sh) invokes GIT_SEQUENCE_EDITOR
  ## and GIT_EDITOR through `/bin/sh -c`, so a POSIX shell script with
  ## forward-slash paths works uniformly across Windows, macOS, and Linux.
  result = dir / (name & ".sh")
  writeFile(result, body)
  when not defined(windows):
    setFilePermissions(result, {fpUserExec, fpUserRead, fpUserWrite})

proc rebaseStart*(repoPath, onto: string, todo: seq[RebaseTodoItem]): GitResult =
  ## Run `git rebase -i` driven by generated sequence & message editor scripts.
  if todo.len == 0:
    return GitResult(code: -1, error: "rebase todo 列表为空")
  requireBookmark(repoPath, "rebase")
  let gd = gitDirOf(repoPath)
  let workDir = (if gd.len > 0: gd else: repoPath / ".git") / "knit" / "rebase"
  createDir(workDir)

  # Defense in depth for a stale page that still sends merge commits: resolve
  # all parent counts in one git call instead of spawning per todo item.
  var mergeSet: Table[string, bool]
  var todoHashes: seq[string]
  for item in todo:
    let h = item.hash.strip()
    if h.len > 0:
      todoHashes.add h
  if todoHashes.len > 0:
    let parentsRes = runGit(repoPath,
      @["rev-list", "--no-walk=unsorted", "--parents"] & todoHashes,
      timeoutMs = 30_000)
    if parentsRes.code == 0:
      for line in parentsRes.output.splitLines():
        let parts = line.splitWhitespace()
        if parts.len > 2:
          mergeSet[parts[0]] = true

  var todoLines: seq[string]
  var msgFiles: seq[string]
  var prevAct = ""
  for idx, item in todo:
    let act = if item.action in ["pick", "reword", "edit", "squash", "fixup", "drop"]:
                item.action
              else: "pick"
    let hash = item.hash.strip()
    if hash.len == 0:
      continue
    if mergeSet.hasKey(hash):
      continue
    todoLines.add(act & " " & hash & " " & item.subject.replace('\n', ' '))
    if act == "reword":
      let msgPath = workDir / ("msg-" & $msgFiles.len & ".txt")
      writeFile(msgPath, item.message)
      msgFiles.add msgPath
    elif act == "squash":
      # Consecutive `squash` lines share a single Git editor invocation.
      if prevAct == "squash" and msgFiles.len > 0:
        if item.message.strip().len > 0:
          let existing = readFile(msgFiles[^1]).strip()
          let merged = if existing.len > 0: existing & "\n\n" & item.message.strip()
                       else: item.message.strip()
          writeFile(msgFiles[^1], merged)
      else:
        let msgPath = workDir / ("msg-" & $msgFiles.len & ".txt")
        writeFile(msgPath, item.message)
        msgFiles.add msgPath
    prevAct = act

  let todoPath = workDir / "todo.txt"
  writeFile(todoPath, todoLines.join("\n") & "\n")
  let counterPath = workDir / "msg-counter.txt"
  writeFile(counterPath, "0")

  let qTodo = todoPath.replace('\\', '/').replace("'", "'\\''")
  let seqEditor = makeEditorScript(workDir, "seq-editor",
    "#!/bin/sh\ncp '" & qTodo & "' \"$1\"\n")

  let msgEditor =
    if msgFiles.len == 0:
      makeEditorScript(workDir, "msg-editor", "#!/bin/sh\nexit 0\n")
    else:
      let qCount = counterPath.replace('\\', '/').replace("'", "'\\''")
      var script = "#!/bin/sh\nIDX=$(cat '" & qCount & "')\n"
      for i, mp in msgFiles:
        let nonEmpty = readFile(mp).strip().len > 0
        if nonEmpty:
          let qmp = mp.replace('\\', '/').replace("'", "'\\''")
          script.add "if [ \"$IDX\" = \"" & $i & "\" ]; then cp '" & qmp & "' \"$1\"; fi\n"
      script.add "echo $((IDX + 1)) > '" & qCount & "'\nexit 0\n"
      makeEditorScript(workDir, "msg-editor", script)

  var args = @["rebase", "-i"]
  if onto.len == 0 or onto == "--root":
    args.add "--root"
  else:
    args.add onto
  let seqCmd = "sh '" & seqEditor.replace('\\', '/').replace("'", "'\\''") & "'"
  let msgCmd = "sh '" & msgEditor.replace('\\', '/').replace("'", "'\\''") & "'"
  let env = @[
    ("GIT_SEQUENCE_EDITOR", seqCmd),
    ("GIT_EDITOR", msgCmd),
  ]
  runGit(repoPath, args, timeoutMs = 120_000, extraEnv = env, retryLock = true)

proc rebaseContinue*(repoPath: string): GitResult =
  let gd = gitDirOf(repoPath)
  let workDir = (if gd.len > 0: gd else: repoPath / ".git") / "knit" / "rebase"
  let msgEditor = workDir / "msg-editor.sh"
  let editorCmd =
    if fileExists(msgEditor):
      "sh '" & msgEditor.replace('\\', '/').replace("'", "'\\''") & "'"
    else:
      "true"
  runGit(repoPath, ["rebase", "--continue"], timeoutMs = 120_000,
         extraEnv = @[("GIT_EDITOR", editorCmd)], retryLock = true)

proc rebaseAbort*(repoPath: string): GitResult =
  runGit(repoPath, ["rebase", "--abort"], timeoutMs = 120_000, retryLock = true)

proc rebaseSkip*(repoPath: string): GitResult =
  runGit(repoPath, ["rebase", "--skip"], timeoutMs = 120_000, retryLock = true)
