# The pinned Nimi uses a GC-free SharedQueue for cross-thread IPC & page events,
# so Knit runs natively under thread-safe ARC (`--mm:atomicArc --threads:on`).
--mm:atomicArc
--threads:on

import std/strutils

when not defined(knitNoLibgit2):
  when defined(windows):
    let prefix = getEnv("LIBGIT2_PREFIX")
    if prefix.len > 0:
      switch("define", "knitLibgit2")
      switch("passC", "-I" & prefix & "/include")
      switch("passL", "-L" & prefix & "/lib")
      if defined(knitLibgit2Static):
        switch("passL", "-Wl,-Bstatic -lgit2 -lssh2 -lmbedtls -lmbedx509 -lmbedcrypto -lz -lpcre2-8 -Wl,-Bdynamic -lwinhttp -lcrypt32 -lrpcrt4 -lole32 -lws2_32 -lsecur32 -lbcrypt")
      else:
        switch("passL", "-lgit2")
    elif defined(knitLibgit2Static):
      switch("define", "knitLibgit2")
      switch("passL", "-lgit2 -lssh2 -lmbedtls -lmbedx509 -lmbedcrypto -lz -lpcre2-8 -lwinhttp -lcrypt32 -lrpcrt4 -lole32 -lws2_32 -lsecur32 -lbcrypt")
  else:
    let (cflags, ccode) = gorgeEx("pkg-config --cflags libgit2")
    let (libs, lcode) = gorgeEx("pkg-config --libs libgit2")
    if ccode == 0 and lcode == 0 and libs.strip().len > 0:
      switch("define", "knitLibgit2")
      for flag in cflags.strip().splitWhitespace():
        if flag.len > 0:
          switch("passC", flag)
      for flag in libs.strip().splitWhitespace():
        if flag.len > 0:
          switch("passL", flag)

# begin Nimble config (version 2)
--noNimblePath
when withDir(thisDir(), system.fileExists("nimble.paths")):
  include "nimble.paths"
# end Nimble config
