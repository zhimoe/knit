## Line-based diff engine for commit/workdir content held in memory.
##
## Produces the same structured hunks Knit's UI consumes (context, add, del
## rows with CR / no-EOL flags). Uses Myers O(ND) with a bounded work budget;
## when a pathological diff exceeds the budget the caller falls back to Git.

import std/[monotimes, strutils, times]

import ../types

type
  TextLine = object
    text: string
    cr: bool
    noEol: bool

  EditOp = object
    kind: char        # '=' | '-' | '+'
    oldIdx: int
    newIdx: int

  DiffOutcome* = object
    ok*: bool
    additions*: int
    deletions*: int
    hunks*: seq[Hunk]

const
  MaxMyersD = 1500
  MaxEditOps = 30_000_000
  MaxLines = 150_000

proc isBinaryData*(data: string): bool =
  ## Matches Git's heuristic: NUL byte within the first 8000 bytes.
  let limit = min(data.len, 8000)
  for i in 0 ..< limit:
    if data[i] == '\0':
      return true
  false

proc splitTextLines(data: string): seq[TextLine] =
  if data.len == 0:
    return @[]
  var start = 0
  while start < data.len:
    let nl = data.find('\n', start)
    if nl < 0:
      var line = data[start .. ^1]
      var cr = false
      if line.len > 0 and line[^1] == '\r':
        cr = true
        line.setLen(line.len - 1)
      result.add TextLine(text: sanitizeUtf8(line), cr: cr, noEol: true)
      break
    else:
      var line = data[start ..< nl]
      var cr = false
      if line.len > 0 and line[^1] == '\r':
        cr = true
        line.setLen(line.len - 1)
      result.add TextLine(text: sanitizeUtf8(line), cr: cr, noEol: false)
      start = nl + 1

proc wsKey(line: TextLine): string =
  result = newStringOfCap(line.text.len + 1)
  for c in line.text:
    if c notin {' ', '\t', '\r', '\n', '\v', '\f'}:
      result.add c
  if line.noEol:
    result.add '\x01'

proc computeOps(a, b: seq[TextLine], ignoreWs: bool,
                ok: var bool): seq[EditOp] =
  ## Myers diff over the full sequences; common prefix/suffix are peeled first.
  let n = a.len
  let m = b.len
  ok = true
  if n == 0:
    result = newSeqOfCap[EditOp](m)
    for j in 0 ..< m:
      result.add EditOp(kind: '+', oldIdx: -1, newIdx: j)
    return
  if m == 0:
    result = newSeqOfCap[EditOp](n)
    for i in 0 ..< n:
      result.add EditOp(kind: '-', oldIdx: i, newIdx: -1)
    return

  var keysA, keysB: seq[string]
  if ignoreWs:
    keysA = newSeq[string](n)
    keysB = newSeq[string](m)
    for i in 0 ..< n: keysA[i] = wsKey(a[i])
    for j in 0 ..< m: keysB[j] = wsKey(b[j])

  template same(i, j: int): bool =
    (if ignoreWs: keysA[i] == keysB[j]
     else: a[i].text == b[j].text and a[i].cr == b[j].cr and a[i].noEol == b[j].noEol)

  var prefix = 0
  while prefix < n and prefix < m and same(prefix, prefix):
    inc prefix
  var suffix = 0
  while suffix < n - prefix and suffix < m - prefix and
      same(n - 1 - suffix, m - 1 - suffix):
    inc suffix
  result = newSeqOfCap[EditOp](n + m)
  for i in 0 ..< prefix:
    result.add EditOp(kind: '=', oldIdx: i, newIdx: i)
  let aStart = prefix
  let aEnd = n - suffix
  let bStart = prefix
  let bEnd = m - suffix
  let an = aEnd - aStart
  let bm = bEnd - bStart
  if an == 0:
    for j in bStart ..< bEnd:
      result.add EditOp(kind: '+', oldIdx: -1, newIdx: j)
  elif bm == 0:
    for i in aStart ..< aEnd:
      result.add EditOp(kind: '-', oldIdx: i, newIdx: -1)
  else:
    if an + bm > 2 * MaxMyersD and an > MaxLines:
      ok = false
      return
    let maxD = min(an + bm, MaxMyersD)
    let off = maxD + 2
    var v = newSeq[int](2 * maxD + 5)
    v[off + 1] = 0
    var trace: seq[seq[int]] = @[]
    var finalD = -1
    var work = 0'i64
    let startTime = getMonoTime()
    for d in 0 .. maxD:
      if d > 0:
        # Snapshot V after step d-1 for k in -(d-1) .. d-1.
        trace.add v[off - (d - 1) .. off + (d - 1)]
      var k = -d
      while k <= d:
        var x: int
        if k == -d or (k != d and v[off + k - 1] < v[off + k + 1]):
          x = v[off + k + 1]
        else:
          x = v[off + k - 1] + 1
        var y = x - k
        while x < an and y < bm and same(aStart + x, bStart + y):
          inc x
          inc y
          inc work
        v[off + k] = x
        if x >= an and y >= bm:
          finalD = d
          break
        inc work
        if work > MaxEditOps or ((work and 0x3ffff) == 0 and
            (getMonoTime() - startTime).inMilliseconds > 150):
          ok = false
          return
        k += 2
      if finalD >= 0:
        break
    if finalD < 0:
      ok = false
      return

    # Backtrack from (an, bm) to (0, 0), recording ops in reverse.
    var revOps = newSeqOfCap[EditOp](an + bm)
    var x = an
    var y = bm
    for curD in countdown(finalD, 1):
      let prev = trace[curD - 1]
      let prevOff = curD - 1
      let k = x - y
      var prevK: int
      if k == -curD or (k != curD and
          prev[prevOff + k - 1] < prev[prevOff + k + 1]):
        prevK = k + 1
      else:
        prevK = k - 1
      let prevX = prev[prevOff + prevK]
      let prevY = prevX - prevK
      while x > prevX and y > prevY:
        dec x
        dec y
        revOps.add EditOp(kind: '=', oldIdx: aStart + x, newIdx: bStart + y)
      if x == prevX:
        revOps.add EditOp(kind: '+', oldIdx: -1, newIdx: bStart + prevY)
      else:
        revOps.add EditOp(kind: '-', oldIdx: aStart + x - 1, newIdx: -1)
      x = prevX
      y = prevY
    while x > 0 and y > 0:
      dec x
      dec y
      revOps.add EditOp(kind: '=', oldIdx: aStart + x, newIdx: bStart + y)
    if x != 0 or y != 0:
      ok = false
      return
    for idx in countdown(revOps.len - 1, 0):
      result.add revOps[idx]
  for k in 0 ..< suffix:
    result.add EditOp(kind: '=', oldIdx: aEnd + k, newIdx: bEnd + k)

proc rangeSpec(start, count: int): string =
  if count == 1:
    $start
  else:
    $start & "," & $count

proc buildHunks(a, b: seq[TextLine], ops: seq[EditOp], contextLines: int,
                additions, deletions: var int): seq[Hunk] =
  let opCount = ops.len
  var oldBefore = newSeq[int](opCount + 1)
  var newBefore = newSeq[int](opCount + 1)
  var changes: seq[int] = @[]
  additions = 0
  deletions = 0
  for i, op in ops:
    oldBefore[i + 1] = oldBefore[i]
    newBefore[i + 1] = newBefore[i]
    case op.kind
    of '=':
      inc oldBefore[i + 1]
      inc newBefore[i + 1]
    of '-':
      inc oldBefore[i + 1]
      inc deletions
      changes.add i
    of '+':
      inc newBefore[i + 1]
      inc additions
      changes.add i
    else:
      discard
  if changes.len == 0:
    return @[]
  let ctx = max(0, contextLines)
  var ci = 0
  while ci < changes.len:
    let first = changes[ci]
    var last = first
    while ci + 1 < changes.len and changes[ci + 1] - last - 1 <= 2 * ctx:
      inc ci
      last = changes[ci]
    let hStart = max(0, first - ctx)
    let hStop = min(opCount, last + ctx + 1)
    let oldLines = oldBefore[hStop] - oldBefore[hStart]
    let newLines = newBefore[hStop] - newBefore[hStart]
    let oldStart = if oldLines > 0: oldBefore[hStart] + 1 else: oldBefore[hStart]
    let newStart = if newLines > 0: newBefore[hStart] + 1 else: newBefore[hStart]
    var hunk = Hunk(
      header: "@@ -" & rangeSpec(oldStart, oldLines) & " +" &
              rangeSpec(newStart, newLines) & " @@",
      oldStart: oldStart,
      oldLines: oldLines,
      newStart: newStart,
      newLines: newLines,
    )
    hunk.rows = newSeqOfCap[DiffRow](hStop - hStart)
    for k in hStart ..< hStop:
      let op = ops[k]
      case op.kind
      of '=':
        let line = if op.oldIdx >= 0: a[op.oldIdx] else: b[op.newIdx]
        hunk.rows.add DiffRow(
          t: "ctx",
          oldNo: oldBefore[k] + 1,
          newNo: newBefore[k] + 1,
          text: line.text,
          cr: line.cr,
          noEol: line.noEol,
        )
      of '-':
        let line = a[op.oldIdx]
        hunk.rows.add DiffRow(
          t: "del",
          oldNo: oldBefore[k] + 1,
          newNo: 0,
          text: line.text,
          cr: line.cr,
          noEol: line.noEol,
        )
      of '+':
        let line = b[op.newIdx]
        hunk.rows.add DiffRow(
          t: "add",
          oldNo: 0,
          newNo: newBefore[k] + 1,
          text: line.text,
          cr: line.cr,
          noEol: line.noEol,
        )
      else:
        discard
    result.add hunk
    inc ci

proc diffText*(oldData, newData: string, contextLines = 3,
               ignoreWhitespace = false): DiffOutcome =
  ## Compute unified hunks between two text blobs. `ok = false` means the
  ## caller should fall back to Git (pathological size/change budget).
  result.ok = true
  if oldData == newData:
    return
  let a = splitTextLines(oldData)
  let b = splitTextLines(newData)
  if a.len > MaxLines or b.len > MaxLines:
    result.ok = false
    return
  var opsOk = true
  let ops = computeOps(a, b, ignoreWhitespace, opsOk)
  if not opsOk:
    result.ok = false
    return
  result.hunks = buildHunks(a, b, ops, contextLines, result.additions,
                            result.deletions)

proc countTextLines(data: string): int =
  if data.len == 0:
    return 0
  var pos = 0
  while pos < data.len:
    let nl = data.find('\n', pos)
    if nl < 0:
      inc result
      break
    inc result
    pos = nl + 1

proc lineHashes(data: string, ignoreWhitespace: bool): seq[uint64] =
  ## Stream line hashes (FNV-1a + length/EOF mixing) without allocating line
  ## strings. Equal hashes are treated as equal lines for statistics.
  if data.len == 0:
    return @[]
  result = newSeqOfCap[uint64](data.len div 24 + 4)
  const FnvOffset = 14695981039346656037'u64
  const FnvPrime = 1099511628211'u64
  var h = FnvOffset
  var lineLen = 0'u64
  var i = 0
  while i < data.len:
    let c = data[i]
    if c == '\n':
      # Mix line terminator and length so "a\n" != "a" (no-EOL) and CR matters.
      h = (h xor 0x0a'u64) * FnvPrime
      h = (h xor lineLen) * FnvPrime
      result.add h
      h = FnvOffset
      lineLen = 0
    else:
      if not (ignoreWhitespace and c in {' ', '\t', '\r', '\v', '\f'}):
        h = (h xor uint64(ord(c))) * FnvPrime
        inc lineLen
    inc i
  if data[^1] != '\n':
    h = (h xor 0x1f'u64) * FnvPrime
    h = (h xor lineLen) * FnvPrime
    result.add h

proc hashedEditDistance(a, b: seq[uint64], ok: var bool): int =
  ## Myers edit distance only (no trace/backtrack): D = dels + adds.
  let n = a.len
  let m = b.len
  ok = true
  if n == 0: return m
  if m == 0: return n
  let maxD = min(n + m, MaxMyersD)
  let off = maxD + 2
  var v = newSeq[int](2 * maxD + 5)
  v[off + 1] = 0
  let startTime = getMonoTime()
  for d in 0 .. maxD:
    var k = -d
    while k <= d:
      var x: int
      if k == -d or (k != d and v[off + k - 1] < v[off + k + 1]):
        x = v[off + k + 1]
      else:
        x = v[off + k - 1] + 1
      var y = x - k
      while x < n and y < m and a[x] == b[y]:
        inc x
        inc y
      v[off + k] = x
      if x >= n and y >= m:
        return d
      k += 2
    if (d and 0x3f) == 0 and (getMonoTime() - startTime).inMilliseconds > 150:
      ok = false
      return 0
  ok = false
  0

proc diffCounts*(oldData, newData: string,
                 ignoreWhitespace = false): tuple[ok: bool, additions, deletions: int] =
  ## Statistics-only diff used by commit file lists: hashed Myers edit distance
  ## avoids line allocations, hunk rows and backtracking; linear fast path for
  ## added/deleted files.
  if oldData == newData:
    return (true, 0, 0)
  if oldData.len == 0:
    return (true, countTextLines(newData), 0)
  if newData.len == 0:
    return (true, 0, countTextLines(oldData))
  let a = lineHashes(oldData, ignoreWhitespace)
  let b = lineHashes(newData, ignoreWhitespace)
  if a.len > MaxLines or b.len > MaxLines:
    return (false, 0, 0)
  var ok = true
  let dist = hashedEditDistance(a, b, ok)
  if not ok:
    return (false, 0, 0)
  let sum = dist + a.len - b.len
  if sum < 0 or (sum and 1) != 0:
    return (false, 0, 0)
  let dels = sum div 2
  let adds = dist - dels
  if adds < 0 or dels < 0:
    return (false, 0, 0)
  (true, adds, dels)
