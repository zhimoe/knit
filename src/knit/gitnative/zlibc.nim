## Optional fast zlib backend (POSIX: system libz, loaded at runtime).
##
## Falls back to the pure-Nim decoder when unavailable or on Windows. Using the
## platform zlib gives C-speed decompression for pack entries (commit/tree/blob)
## without adding a build-time dependency: the library is resolved with
## dlopen/dlsym by Nim's `dynlib` pragma, and failures simply return ok=false.

when defined(posix) and not defined(knitPureZlib):

  const ZlibLib = when defined(macosx): "libz.1.dylib" else: "libz.so.1"

  type
    ZStream {.bycopy.} = object
      nextIn: ptr uint8
      availIn: uint32
      totalIn: culong
      nextOut: ptr uint8
      availOut: uint32
      totalOut: culong
      msg: cstring
      state: pointer
      zalloc: pointer
      zfree: pointer
      opaque: pointer
      dataType: cint
      adler: culong
      reserved: culong

  proc zlibVersionRaw(): cstring {.cdecl, importc: "zlibVersion", dynlib: ZlibLib.}
  proc inflateInit2Raw(strm: ptr ZStream, windowBits: cint, version: cstring,
                       streamSize: cint): cint
    {.cdecl, importc: "inflateInit2_", dynlib: ZlibLib.}
  proc inflateRaw(strm: ptr ZStream, flush: cint): cint
    {.cdecl, importc: "inflate", dynlib: ZlibLib.}
  proc inflateEndRaw(strm: ptr ZStream): cint
    {.cdecl, importc: "inflateEnd", dynlib: ZlibLib.}

  const
    ZOk = 0
    ZStreamEnd = 1
    ZBufError = -5
    ZNoFlush = 0

  proc initZlibProbe(): bool =
    try:
      let ver = zlibVersionRaw()
      result = ver != nil and ver[0] != '\0'
    except CatchableError:
      result = false

  let zlibAvailable = initZlibProbe()

  proc probeZlib(): bool {.inline.} =
    zlibAvailable

  proc hasFastZlib*(): bool = zlibAvailable

  proc inflateFromFileFast*(f: File, expected: int): tuple[ok: bool, data: string] =
    ## Inflate a zlib stream from the file's current position into an output
    ## buffer of `expected` bytes. Returns ok=false if zlib is unavailable or
    ## the stream does not produce exactly `expected` bytes.
    if expected < 0:
      return (false, "")
    if not probeZlib():
      return (false, "")
    var strm: ZStream
    let rc = inflateInit2Raw(addr strm, 15, zlibVersionRaw(), cint(sizeof(ZStream)))
    if rc != ZOk:
      return (false, "")
    defer:
      discard inflateEndRaw(addr strm)
    # One spare byte lets zlib finish the stream/trailer when the output is
    # exactly full; any extra output is detected via totalOut.
    var outStr = newString(expected + 1)
    strm.nextOut = cast[ptr uint8](addr outStr[0])
    strm.availOut = uint32(expected + 1)
    var inBuf: array[4096, byte]
    var totalOut = 0
    while true:
      if strm.availIn == 0:
        let n = f.readBuffer(addr inBuf[0], inBuf.len)
        if n <= 0:
          break
        strm.nextIn = cast[ptr uint8](addr inBuf[0])
        strm.availIn = uint32(n)
      let r = inflateRaw(addr strm, ZNoFlush)
      totalOut = int(strm.totalOut)
      if r == ZStreamEnd:
        if totalOut != expected:
          return (false, "")
        outStr.setLen(expected)
        return (true, outStr)
      if totalOut > expected:
        return (false, "")
      if r == ZBufError and strm.availIn == 0:
        # Consumed the current input chunk; read more and continue.
        continue
      if r != ZOk:
        return (false, "")
    (false, "")

  proc inflateFromMemFast*(mem: ptr UncheckedArray[byte], avail: int,
                           expected: int): tuple[ok: bool, data: string] =
    ## Inflate a zlib stream from a memory slice into an output buffer of
    ## exactly `expected` bytes.
    if mem == nil or avail < 2 or expected < 0 or avail > high(uint32).int:
      return (false, "")
    if not probeZlib():
      return (false, "")
    var strm: ZStream
    let rc = inflateInit2Raw(addr strm, 15, zlibVersionRaw(), cint(sizeof(ZStream)))
    if rc != ZOk:
      return (false, "")
    defer:
      discard inflateEndRaw(addr strm)
    var outStr = newString(expected + 1)
    strm.nextIn = cast[ptr uint8](mem)
    strm.availIn = uint32(avail)
    strm.nextOut = cast[ptr uint8](addr outStr[0])
    strm.availOut = uint32(expected + 1)
    let r = inflateRaw(addr strm, ZNoFlush)
    let totalOut = int(strm.totalOut)
    if r == ZStreamEnd and totalOut == expected:
      outStr.setLen(expected)
      return (true, outStr)
    (false, "")

  proc inflateFromStringFast*(compressed: string): tuple[ok: bool, data: string] =
    ## Inflate a complete zlib stream held in memory, growing output chunks.
    if compressed.len == 0:
      return (false, "")
    if not probeZlib():
      return (false, "")
    var strm: ZStream
    let rc = inflateInit2Raw(addr strm, 15, zlibVersionRaw(), cint(sizeof(ZStream)))
    if rc != ZOk:
      return (false, "")
    defer:
      discard inflateEndRaw(addr strm)
    strm.nextIn = cast[ptr uint8](unsafeAddr compressed[0])
    strm.availIn = uint32(compressed.len)
    var resultStr = newStringOfCap(max(64, compressed.len * 2))
    var chunk: array[32768, byte]
    while true:
      strm.nextOut = cast[ptr uint8](addr chunk[0])
      strm.availOut = uint32(chunk.len)
      let r = inflateRaw(addr strm, ZNoFlush)
      let produced = chunk.len - int(strm.availOut)
      if produced > 0:
        let oldLen = resultStr.len
        resultStr.setLen(oldLen + produced)
        copyMem(addr resultStr[oldLen], addr chunk[0], produced)
      if r == ZStreamEnd:
        return (true, resultStr)
      if r != ZOk:
        return (false, "")
      if strm.availIn == 0 and produced == 0:
        return (false, "")

else:
  proc hasFastZlib*(): bool =
    false

  proc inflateFromFileFast*(f: File, expected: int): tuple[ok: bool, data: string] =
    discard f
    discard expected
    (false, "")

  proc inflateFromMemFast*(mem: ptr UncheckedArray[byte], avail: int,
                           expected: int): tuple[ok: bool, data: string] =
    discard mem
    discard avail
    discard expected
    (false, "")

  proc inflateFromStringFast*(compressed: string): tuple[ok: bool, data: string] =
    discard compressed
    (false, "")
