## Minimal pure-Nim zlib/DEFLATE decoder for reading Git objects.
##
## Git objects are zlib streams (DEFLATE + 2-byte header + Adler-32). Keeping
## the decoder in-process avoids spawning `git cat-file` per object and works
## on every platform without linking zlib. The decoder follows RFC 1950/1951
## and intentionally skips Adler-32 verification (Git already validates object
## hashes where it matters; a corrupt stream still fails structural checks).
##
## Performance notes: bits are buffered in a 64-bit word and refilled a byte
## at a time from a buffered file reader; Huffman decoding consumes from the
## local word rather than branching per bit. This keeps object decompression in
## the tens of microseconds range on typical commit/tree/blob payloads.

type
  InflateError* = object of CatchableError

  ByteInput = object
    mode: uint8        # 0 = string, 1 = file, 2 = memory slice
    f: File
    data: string
    dataPos: int
    mem: ptr UncheckedArray[byte]
    memPos: int
    memLen: int
    buf: array[16384, byte]
    bufPos: int
    bufLen: int
    atEof: bool

  BitReader = object
    input: ptr ByteInput
    bitBuf: uint64
    bitCnt: int
    eof: bool

  Huffman = object
    counts: array[16, int]
    symbols: seq[int]

proc rawByte(inp: var ByteInput): int {.inline.} =
  if inp.mode == 1'u8:
    if inp.bufPos >= inp.bufLen:
      if inp.atEof:
        return -1
      let n = inp.f.readBuffer(addr inp.buf[0], inp.buf.len)
      if n <= 0:
        inp.atEof = true
        return -1
      inp.bufPos = 0
      inp.bufLen = n
    result = int(inp.buf[inp.bufPos])
    inc inp.bufPos
  elif inp.mode == 2'u8:
    if inp.memPos >= inp.memLen:
      return -1
    result = int(inp.mem[inp.memPos])
    inc inp.memPos
  else:
    if inp.dataPos >= inp.data.len:
      return -1
    result = ord(inp.data[inp.dataPos])
    inc inp.dataPos

proc initBits(input: ptr ByteInput): BitReader =
  BitReader(input: input)

proc fillBits(r: var BitReader, need: int) {.inline.} =
  while r.bitCnt < need and not r.eof:
    let b = rawByte(r.input[])
    if b < 0:
      r.eof = true
      break
    r.bitBuf = r.bitBuf or (uint64(b) shl r.bitCnt)
    r.bitCnt += 8

proc getBit(r: var BitReader): int {.inline.} =
  if r.bitCnt == 0:
    fillBits(r, 8)
    if r.bitCnt == 0:
      raise newException(InflateError, "unexpected end of deflate stream")
  result = int(r.bitBuf and 1'u64)
  r.bitBuf = r.bitBuf shr 1
  dec r.bitCnt

proc getBits(r: var BitReader, n: int): int {.inline.} =
  if n == 0:
    return 0
  if r.bitCnt < n:
    fillBits(r, n)
    if r.bitCnt < n:
      raise newException(InflateError, "unexpected end of deflate stream")
  result = int(r.bitBuf and ((1'u64 shl n) - 1'u64))
  r.bitBuf = r.bitBuf shr n
  r.bitCnt -= n

proc alignByte(r: var BitReader) {.inline.} =
  r.bitCnt = 0
  r.bitBuf = 0

proc buildHuffman(lengths: openArray[int]): Huffman =
  for l in lengths:
    if l < 0 or l > 15:
      raise newException(InflateError, "invalid huffman code length")
    if l > 0:
      inc result.counts[l]
  # Reject over-subscribed trees; incomplete trees are valid for distance
  # codes (single-code trees) and are tolerated by decode().
  var left = 1
  for len in 1 .. 15:
    left = (left shl 1) - result.counts[len]
    if left < 0:
      raise newException(InflateError, "over-subscribed huffman tree")
  var offs: array[16, int]
  var total = 0
  for len in 1 .. 15:
    offs[len] = total
    total += result.counts[len]
  result.symbols = newSeq[int](total)
  for sym, l in lengths:
    if l > 0:
      result.symbols[offs[l]] = sym
      inc offs[l]

proc decodeSymbol(r: var BitReader, h: Huffman): int {.inline.} =
  if r.bitCnt < 15:
    fillBits(r, 15)
  let avail = r.bitCnt
  var bits = r.bitBuf
  var code = 0
  var first = 0
  var index = 0
  for len in 1 .. 15:
    if len > avail:
      raise newException(InflateError, "unexpected end of deflate stream")
    code = (code shl 1) or int(bits and 1'u64)
    bits = bits shr 1
    let count = h.counts[len]
    if code - first < count:
      let sym = h.symbols[index + code - first]
      r.bitBuf = r.bitBuf shr len
      r.bitCnt = avail - len
      return sym
    index += count
    first = (first + count) shl 1
  raise newException(InflateError, "invalid huffman code")

const
  LenBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
             35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
  LenExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
              3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
  DistBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
              257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193,
              12289, 16385, 24577]
  DistExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
               7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
  CodeLenOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

proc makeFixedTables(): tuple[lit, dist: Huffman] =
  var litLens = newSeq[int](288)
  for i in 0 .. 143: litLens[i] = 8
  for i in 144 .. 255: litLens[i] = 9
  for i in 256 .. 279: litLens[i] = 7
  for i in 280 .. 287: litLens[i] = 8
  var distLens = newSeq[int](32)
  for i in 0 .. 31: distLens[i] = 5
  result.lit = buildHuffman(litLens)
  result.dist = buildHuffman(distLens)

let fixedTables = makeFixedTables()

proc inflateBlock(r: var BitReader, lit, dist: Huffman, outStr: var string) =
  while true:
    let sym = r.decodeSymbol(lit)
    if sym < 256:
      outStr.add char(sym)
    elif sym == 256:
      return
    else:
      let li = sym - 257
      if li < 0 or li >= LenBase.len:
        raise newException(InflateError, "invalid length symbol")
      let length = LenBase[li] + r.getBits(LenExtra[li])
      let dsym = r.decodeSymbol(dist)
      if dsym < 0 or dsym >= DistBase.len:
        raise newException(InflateError, "invalid distance symbol")
      let distance = DistBase[dsym] + r.getBits(DistExtra[dsym])
      if distance <= 0 or distance > outStr.len:
        raise newException(InflateError, "distance beyond output start")
      let start = outStr.len - distance
      if length <= distance:
        let oldLen = outStr.len
        outStr.setLen(oldLen + length)
        copyMem(addr outStr[oldLen], addr outStr[start], length)
      else:
        # Overlapping run: byte-by-byte repeats the pattern.
        for i in 0 ..< length:
          outStr.add outStr[start + i]

proc readDynamicTables(r: var BitReader): tuple[lit, dist: Huffman] =
  let hlit = r.getBits(5) + 257
  let hdist = r.getBits(5) + 1
  let hclen = r.getBits(4) + 4
  if hlit > 286 or hdist > 30:
    raise newException(InflateError, "invalid dynamic huffman counts")
  var clLens = newSeq[int](19)
  for i in 0 ..< hclen:
    clLens[CodeLenOrder[i]] = r.getBits(3)
  let clTree = buildHuffman(clLens)
  var lengths = newSeq[int](hlit + hdist)
  var i = 0
  while i < lengths.len:
    let sym = r.decodeSymbol(clTree)
    if sym <= 15:
      lengths[i] = sym
      inc i
    elif sym == 16:
      if i == 0:
        raise newException(InflateError, "repeat code without previous length")
      let repeat = 3 + r.getBits(2)
      if i + repeat > lengths.len:
        raise newException(InflateError, "code length repeat overflow")
      let prev = lengths[i - 1]
      for _ in 0 ..< repeat:
        lengths[i] = prev
        inc i
    elif sym == 17:
      let repeat = 3 + r.getBits(3)
      if i + repeat > lengths.len:
        raise newException(InflateError, "code length repeat overflow")
      inc i, repeat
    elif sym == 18:
      let repeat = 11 + r.getBits(7)
      if i + repeat > lengths.len:
        raise newException(InflateError, "code length repeat overflow")
      inc i, repeat
    else:
      raise newException(InflateError, "invalid code length symbol")
  result.lit = buildHuffman(lengths.toOpenArray(0, hlit - 1))
  result.dist = buildHuffman(lengths.toOpenArray(hlit, hlit + hdist - 1))

proc inflateDeflate(r: var BitReader, expected = -1): string =
  ## Decode raw DEFLATE (RFC 1951) from `r` until the final block.
  if expected > 0:
    result = newStringOfCap(expected)
  var finalBlock = false
  while not finalBlock:
    finalBlock = r.getBit() == 1
    let btype = r.getBits(2)
    case btype
    of 0:
      r.alignByte()
      let b0 = rawByte(r.input[])
      let b1 = rawByte(r.input[])
      if b0 < 0 or b1 < 0:
        raise newException(InflateError, "truncated stored block")
      let len = b0 or (b1 shl 8)
      let n0 = rawByte(r.input[])
      let n1 = rawByte(r.input[])
      if n0 < 0 or n1 < 0:
        raise newException(InflateError, "truncated stored block length")
      let nlen = n0 or (n1 shl 8)
      if (len xor 0xffff) != nlen:
        raise newException(InflateError, "stored block length mismatch")
      for _ in 0 ..< len:
        let b = rawByte(r.input[])
        if b < 0:
          raise newException(InflateError, "truncated stored block data")
        result.add char(b)
    of 1:
      inflateBlock(r, fixedTables.lit, fixedTables.dist, result)
    of 2:
      let tables = readDynamicTables(r)
      inflateBlock(r, tables.lit, tables.dist, result)
    else:
      raise newException(InflateError, "invalid deflate block type")
  if expected >= 0 and result.len != expected:
    raise newException(InflateError, "decompressed size mismatch")

proc inflateZlibString*(compressed: string): string =
  ## Inflate a complete RFC 1950 zlib stream held in memory.
  if compressed.len < 2:
    raise newException(InflateError, "truncated zlib header")
  var input = ByteInput(mode: 0'u8, data: compressed)
  let cmf = rawByte(input)
  let flg = rawByte(input)
  if cmf < 0 or flg < 0 or (cmf and 0x0f) != 8 or
      ((cmf shl 8) or flg) mod 31 != 0:
    raise newException(InflateError, "invalid zlib header")
  if (flg and 0x20) != 0:
    for _ in 0 ..< 4:
      if rawByte(input) < 0:
        raise newException(InflateError, "truncated zlib dictionary")
  var r = initBits(addr input)
  result = inflateDeflate(r)

proc inflateZlibFromFile*(f: File): string =
  ## Inflate a zlib stream starting at the file's current position.
  var input = ByteInput(mode: 1'u8, f: f)
  let cmf = rawByte(input)
  let flg = rawByte(input)
  if cmf < 0 or flg < 0 or (cmf and 0x0f) != 8 or
      ((cmf shl 8) or flg) mod 31 != 0:
    raise newException(InflateError, "invalid zlib header")
  if (flg and 0x20) != 0:
    for _ in 0 ..< 4:
      if rawByte(input) < 0:
        raise newException(InflateError, "truncated zlib dictionary")
  var r = initBits(addr input)
  result = inflateDeflate(r)

proc inflateZlibMem*(mem: ptr UncheckedArray[byte], avail: int): string =
  ## Inflate a zlib stream stored in a memory slice (pure-Nim fallback).
  if mem == nil or avail < 2:
    raise newException(InflateError, "truncated zlib header")
  var input = ByteInput(mode: 2'u8, mem: mem, memLen: avail)
  let cmf = rawByte(input)
  let flg = rawByte(input)
  if cmf < 0 or flg < 0 or (cmf and 0x0f) != 8 or
      ((cmf shl 8) or flg) mod 31 != 0:
    raise newException(InflateError, "invalid zlib header")
  if (flg and 0x20) != 0:
    for _ in 0 ..< 4:
      if rawByte(input) < 0:
        raise newException(InflateError, "truncated zlib dictionary")
  var r = initBits(addr input)
  result = inflateDeflate(r)
