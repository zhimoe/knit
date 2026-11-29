## Background IPC service registry facade (docs/03 §3.1).
##
## Individual domain handlers live under `src/knit/services/` so parallel
## changes to Repo, Log/Diff, Stage/Commit, Branch/Remote, Rebase/Merge, or
## Shelf/Worktree/Agent never collide in one file.

import ./services/[repo_svc, log_diff_svc, stage_commit_svc,
                   branch_remote_svc, rebase_merge_svc, shelf_worktree_svc]

export repo_svc.statusBatch

proc registerKnitServices*() =
  registerRepoService()
  registerLogDiffServices()
  registerStageCommitServices()
  registerBranchRemoteServices()
  registerRebaseMergeServices()
  registerShelfWorktreeMiscServices()
