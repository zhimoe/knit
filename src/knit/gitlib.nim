## Facade for libgit2 in-process read operations.
##
## Raw `importc` C bindings live exclusively in `gitlib/ffi.nim`.

proc hasLibgit2*(): bool =
  when defined(knitLibgit2): true
  else: false

when defined(knitLibgit2):
  import ./gitlib/[ffi, read, diff_blame]
  export ffi.ensureInit
  export read, diff_blame
