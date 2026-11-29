## Unified facade for Knit's git read/write operations (docs/04).
##
## Write operations always execute via the git CLI (`git/write_cli.nim`,
## `git/branch_remote.nim`, `git/rebase.nim`); read operations dispatch to
## in-process libgit2 (`gitlib.nim`) when linked or fall back to `git/read_cli.nim`.

import ./types
import ./git/[runner, read_cli, write_cli, branch_remote, rebase]

export types.sanitizeUtf8
export runner, read_cli, write_cli, branch_remote, rebase
