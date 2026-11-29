## Facade for libgit2 in-process read operations (docs/04, docs/07 M1.1).
##
## Raw `importc` C bindings live exclusively in `gitlib/ffi.nim` (AGENTS.md §3).

proc hasLibgit2*(): bool =
  when defined(knitLibgit2): true
  else: false

when defined(knitLibgit2):
  import ./gitlib/[ffi, read, diff_blame]
  export ffi.ensureInit
  export read, diff_blame
