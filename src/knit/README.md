# `src/knit` — Host Backend Module Boundaries

This directory implements Knit's native host backend on top of [nimi](https://github.com/zhimoe/nimi) (`--mm:atomicArc --threads:on`).
UI-thread window and `Shell.*` methods stay exclusively in `../main.nim`; every module here is safe to call from Nimi's `SharedQueue` background worker pool.

## Dependency DAG (Bottom → Top)

1. **Foundation & SSOT**
   - `env.nim`: Single source of truth for `KnitVersion`, `EnvKnit*` keys, `BlockedGitEnv`, `DefaultExcludeGlobs`, and `buildSanitizedGitEnv`.
   - `types.nim`: Wire data structures, `toJson` encoders, `okEnvelope` / `errEnvelope`, `repoId` (FIPS 180-4 SHA-1), `normalizePath`, and `sanitizeUtf8`.
   - `events.nim`: Thread-safe page event forwarder (`emitEvent` -> `nimi/core/pageevents`, plus the headless test observer).
   - `store.nim`: Atomic JSON persistence for `settings.json`, `state.json`, and `index.json`.
   - `logger.nim`: Rolling log writer with repo-path hashing (`path#<repoId>`) and token redaction.

2. **Git Read / Write Layer**
   - `gitnative.nim` + `gitnative/{inflate,zlibc,store,diffengine,ops}.nim`: Dependency-free in-process Git reader (loose + pack v2 objects, refs, commit graph log, trees/blobs, Myers line diff, image blobs). Pack indexes/objects/commit metadata use bounded process caches; POSIX optionally uses system libz via runtime loading with a pure-Nim DEFLATE fallback. Unsupported cases return `ok = false` so callers fall back to libgit2/CLI.
   - `gitlib.nim` + `gitlib/{ffi,read,diff_blame}.nim`: In-process `libgit2` read bindings (`status`, `statusEntries`, `refs`, `log`, `commitFiles`, `diff`, `blame`, `worktrees`). **All `importc` declarations live exclusively in `gitlib/ffi.nim`**; handles are opened and freed via `defer` inside a single call.
   - `gitops.nim` + `git/{runner,read_cli,write_cli,branch_remote,rebase}.nim`:
     - `git/runner.nim`: Child-process `git` execution, timeout + tree kill, `index.lock` backoff, and 500-entry shared console ring.
     - `git/read_cli.nim`: Read dispatch (native reader first, then `libgit2` when linked, CLI fallback) + porcelain v2 / numstat / blame / reflog parsers.
     - `git/write_cli.nim`: Stage, hunk/line patch, discard/reset with [snapshot limitations](../../docs/04-git-layer.md), commit, cherry-pick, revert, stash/patch, `.gitignore`, binary conflict side.
     - `git/branch_remote.nim`: Fetch, pull, push, branch, merge, tag, remote, worktree, clone/init.
     - `git/rebase.nim`: Interactive `git rebase -i` plan, state inspection, and sequence/message editor script runner.

3. **Domain Algorithms & Sessions**
   - `index.nim`: Incremental filesystem-only workspace scanner (`dirMtimes` cache).
   - `diff.nim`: Unified diff parser, UTF-16 CJK-safe word-level LCS highlights, range diff, and bounded base64 image diff preview.
   - `merge.nim`: Conflict marker parser (`ours` / `base` / `theirs`) and path-confined resolution writer.
   - `terminal.nim`: PTY-backed workspace shell sessions, raw input writes, resize, and process-tree cleanup.
   - `pty.nim`: Cross-platform pseudo-terminal bridge (POSIX `posix_openpt`/`fork`/`execve`; Windows ConPTY).

4. **Background IPC Services**
   - `services.nim` + `services/{common,repo_svc,log_diff_svc,stage_commit_svc,branch_remote_svc,rebase_merge_svc,shelf_worktree_svc}.nim`:
     - `common.nim`: Shared JSON argument decoders, 250,000-byte response guard, stderr-to-kind mapping, and 64-stripe per-repo write locks.
     - Domain `*_svc.nim` modules isolate `Repo`, `Log`/`Diff`/`Blame`, `Stage`/`Commit`, `Branch`/`Tag`/`Remote`, `Merge`/`Rebase`, and `Shelf`/`Worktree`/`Term`/`Git`/`External` so parallel feature work does not collide.

## Independent Verification

```sh
./scripts/check.sh
nim c -r --hints:off --path:../nimi/src tests/test_all.nim
nim c -r --hints:off -d:knitNoLibgit2 --path:../nimi/src tests/test_all.nim
```
