// Context menus, filter popovers, command palette actions, and data-action dispatch.

import { api } from '../api';
import type { Commit, ContextMenuItem, FileEntry, Repo } from '../types';
import { messageHistory, saveUi } from '../draft';
import { mountContextMenu } from '../views/contextmenu';
import { basenameOf } from '../views/icons';
import {
  renderAuthorFilterPopover,
  renderBranchFilterPopover,
  renderCommandPalette,
  renderHistoryPopover,
  renderMoreFiltersPopover,
  renderPathFilterPopover,
  renderPickaxePopover,
  renderSidebarMorePopover,
  renderTimeFilterPopover,
  renderToolsPopover,
} from '../views/popover';
import { visibleRepos } from '../views/sidebar';
import { changeKey, filePaths } from '../views/util';
import { currentCommit, lsSet, selectedRepo, state, visibleCommitList } from '../state';
import { applyTheme, showPopover, toast } from '../ui-feedback';
import {
  applySidebarCollapsed,
  askConfirm,
  render,
  renderAuxArea,
  renderChangesArea,
  renderDetailsArea,
  renderFullDiffOnly,
  renderLogArea,
  renderModal,
  renderSidebarOnly,
  renderTerminalOnly,
  report,
} from '../render';
import {
  addExtraRoot,
  closeFullDiff,
  loadChangeDiff,
  loadCommitFiles,
  loadLog,
  loadMoreLog,
  loadShelf,
  openCommitDiff,
  openFullDiff,
  refreshAfterWrite,
  refreshStatus,
  rescan,
  resetLogScroll,
  selectRepo,
  stepDiffFile,
  switchTab,
} from './loader';
import { openDiscardModal, stageFilesBatch } from './stage-merge';
import {
  clearMultiSelect,
  enterCompareMode,
  openBranchModal,
  runBatchCherryPick,
  runBranchFetch,
  runBranchPull,
  runBranchPush,
  runFetchAllRepos,
  runMergeAbort,
  swapCompareMode,
} from './branch-remote';
import {
  loadMoreBlame,
  openBlameFor,
  openRebaseModal,
  openReflogModal,
  openRepoModal,
  openSettingsModal,
  openWorktreeModal,
  runRebaseOp,
} from './modals-blame';
import { clearActiveTerminal } from './terminal';
import { addTerminalTab, ensureTerminalTab, startTerminalSession } from '../terminal-session';

// --- event delegation -----------------------------------------------------

export function openFilterPopover(kind: string, anchor: HTMLElement): void {
  if (kind === 'sidebar-more') {
    showPopover(anchor, 'pop-sidebar-more', renderSidebarMorePopover(), 240, 'left');
    return;
  }
  if (kind === 'tools') {
    showPopover(anchor, 'pop-tools', renderToolsPopover(), 260, 'right');
    return;
  }
  if (kind === 'morefilters') {
    showPopover(anchor, 'pop-morefilters', renderMoreFiltersPopover(state.fileFilter, state.pickaxeQuery), 290, 'left');
    return;
  }
  const repo = selectedRepo();
  if (!repo) return;
  if (kind === 'branch') {
    showPopover(anchor, 'pop-branch', renderBranchFilterPopover(repo, state.branchAll), 290, 'left');
  } else if (kind === 'author') {
    const authors = Array.from(new Set(state.commits.map((c) => c.author.name))).sort();
    showPopover(anchor, 'pop-author', renderAuthorFilterPopover(repo, authors, state.authorFilter), 260, 'left');
  } else if (kind === 'time') {
    showPopover(anchor, 'pop-time', renderTimeFilterPopover(repo, state.timeFilter), 260, 'left');
  } else if (kind === 'path') {
    showPopover(
      anchor,
      'pop-path',
      renderPathFilterPopover(repo, state.fileFilter, state.changes, state.commitFiles),
      310,
      'left',
    );
  } else if (kind === 'pickaxe') {
    showPopover(
      anchor,
      'pop-pickaxe',
      renderPickaxePopover(repo, state.pickaxeQuery, state.pickaxeRegex),
      310,
      'left',
    );
    window.setTimeout(() => {
      (document.getElementById('pickaxeInput') as HTMLInputElement | null)?.focus();
    }, 0);
  } else if (kind === 'history') {
    showPopover(anchor, 'pop-history', renderHistoryPopover(messageHistory()), 320, 'right');
  }
}

export function openCommitContextMenu(commit: Commit, x: number, y: number): void {
  const repo = selectedRepo();
  if (!repo) return;
  const headCommit = state.commits[0] ?? null;
  const canCompareHead = Boolean(headCommit && headCommit.hash !== commit.hash);
  const items: ContextMenuItem[] = [
    { id: 'copy-hash', label: `复制完整哈希 (${commit.shortHash})`, icon: 'copy' },
    { id: 'copy-subject', label: '复制提交信息', icon: 'copy' },
    { id: 'd1', divider: true },
    { id: 'new-branch', label: '从此处新建分支…', icon: 'branch' },
    { id: 'new-tag', label: '从此处新建标签…', icon: 'tag' },
    ...(canCompareHead ? [{ id: 'compare-head', label: '与 HEAD 对比差异', icon: 'split' }] : []),
    { id: 'd2', divider: true },
    { id: 'cherry', label: 'Cherry-pick 到当前分支', icon: 'check' },
    { id: 'revert', label: 'Revert 回滚此提交', icon: 'undo' },
    { id: 'rebase', label: 'Rebase -i（以此提交为基点）…', icon: 'branch' },
    { id: 'patch', label: '导出补丁到 Shelf', icon: 'layers' },
    { id: 'd3', divider: true },
    { id: 'reset-soft', label: 'Reset --soft 到此提交', icon: 'undo' },
    { id: 'reset-mixed', label: 'Reset --mixed 到此提交', icon: 'undo' },
    { id: 'reset-hard', label: 'Reset --hard 到此提交（危险）', icon: 'undo', danger: true },
  ];
  mountContextMenu(items, x, y, (id) => {
    void (async () => {
      if (id === 'copy-hash') {
        await navigator.clipboard.writeText(commit.hash).catch(() => undefined);
        toast(`已复制 ${commit.shortHash}`, 'success');
      } else if (id === 'copy-subject') {
        await navigator.clipboard.writeText(commit.subject).catch(() => undefined);
        toast('已复制提交信息', 'success');
      } else if (id === 'new-branch') {
        await openBranchModal('branches', true);
        const startEl = document.getElementById('bmNewStart') as HTMLInputElement | null;
        if (startEl) startEl.value = commit.shortHash;
        (document.getElementById('bmNewName') as HTMLInputElement | null)?.focus();
      } else if (id === 'new-tag') {
        await openBranchModal('tags');
        const targetEl = document.getElementById('tagNewTarget') as HTMLInputElement | null;
        if (targetEl) targetEl.value = commit.shortHash;
        (document.getElementById('tagNewName') as HTMLInputElement | null)?.focus();
      } else if (id === 'compare-head' && headCommit) {
        state.selectedHashes = new Set([commit.hash, headCommit.hash]);
        renderLogArea();
        await enterCompareMode(commit, headCommit);
      } else if (id === 'cherry') {
        await handleDataAct('cherry');
      } else if (id === 'revert') {
        await handleDataAct('revert');
      } else if (id === 'rebase') {
        await openRebaseModal();
      } else if (id === 'patch') {
        await handleDataAct('patch');
      } else if (id === 'reset-soft' || id === 'reset-mixed' || id === 'reset-hard') {
        await runCommandAction(id);
      }
    })();
  });
}

export function openChangeFileContextMenu(file: FileEntry, x: number, y: number): void {
  const repo = selectedRepo();
  if (!repo) return;
  const isStaged = file.group === 'staged';
  const cleanPattern = file.path.replace(/\/+$/, '');
  const items: ContextMenuItem[] = [
    { id: 'toggle-stage', label: isStaged ? '取消暂存' : '暂存此文件', icon: 'check' },
    { id: 'open-editor', label: '在外部编辑器打开', icon: 'edit' },
    { id: 'reveal', label: '在访达 / 资源管理器中显示', icon: 'folder' },
    { id: 'copy-path', label: '复制相对路径', icon: 'copy' },
    ...(file.untracked ? [] : [{ id: 'history', label: '查看文件提交历史', icon: 'history' }]),
    { id: 'd1', divider: true },
    { id: 'gitignore', label: `添加到 .gitignore (${basenameOf(cleanPattern)})`, icon: 'eye-off' },
    { id: 'discard', label: file.untracked || !repo.head ? '删除文件（无快照）' : '放弃更改（先保存快照）', icon: 'undo', danger: true },
  ];
  mountContextMenu(items, x, y, (id) => {
    void (async () => {
      if (id === 'toggle-stage') {
        await stageFilesBatch(filePaths(file), !isStaged);
      } else if (id === 'open-editor') {
        await api.openFile(`${repo.path}/${file.path}`, 0).catch(report);
      } else if (id === 'reveal') {
        await api.revealPath(`${repo.path}/${file.path}`).catch(report);
      } else if (id === 'copy-path') {
        await navigator.clipboard.writeText(file.path).catch(() => undefined);
        toast(`已复制 ${file.path}`, 'success');
      } else if (id === 'history') {
        state.fileFilter = file.path;
        state.commitIndex = 0;
        await switchTab('log');
        await loadLog();
        const first = state.commitFiles[0];
        if (first) await openCommitDiff(first);
        render();
      } else if (id === 'gitignore') {
        try {
          await api.addGitignore(repo.path, file.path);
          toast(`已将 ${file.path} 写入 .gitignore`, 'success');
          await refreshAfterWrite(false);
        } catch (error) {
          report(error);
        }
      } else if (id === 'discard') {
        state.modal = { kind: 'discard', data: { repoPath: repo.path, head: repo.head, targets: [file] } };
        renderModal();
      }
    })();
  });
}

export function openRepoContextMenu(repo: Repo, x: number, y: number): void {
  const items: ContextMenuItem[] = [
    { id: 'reveal', label: '在访达 / 资源管理器中打开', icon: 'folder' },
    { id: 'terminal', label: '在内置终端中打开', icon: 'terminal' },
    { id: 'copy-path', label: '复制仓库路径', icon: 'copy' },
    { id: 'd1', divider: true },
    { id: 'fetch', label: 'Fetch 全部远端', icon: 'refresh' },
    { id: 'pull', label: 'Pull 当前分支', icon: 'arrow-down' },
    { id: 'push', label: 'Push 当前分支', icon: 'arrow-up' },
    { id: 'd2', divider: true },
    { id: 'exclude', label: '从仓库列表中排除', icon: 'eye-off', danger: true },
  ];
  mountContextMenu(items, x, y, (id) => {
    void (async () => {
      if (id === 'reveal') {
        await api.revealPath(repo.path).catch(report);
      } else if (id === 'copy-path') {
        await navigator.clipboard.writeText(repo.path).catch(() => undefined);
        toast(`已复制 ${repo.path}`, 'success');
      } else if (id === 'exclude') {
        if (!state.excluded.includes(repo.path)) state.excluded.push(repo.path);
        if (state.host) void api.setExclusions(state.host.excludeGlobs, state.excluded).catch(report);
        if (state.selectedPath === repo.path) {
          const next = visibleRepos(state.repos, state.excluded, state.query)[0];
          if (next) await selectRepo(next.path);
          else {
            state.selectedPath = '';
            render();
          }
        } else {
          renderSidebarOnly();
        }
      } else {
        if (state.selectedPath !== repo.path) await selectRepo(repo.path);
        if (id === 'terminal') {
          state.termOpen = true;
          const tab = ensureTerminalTab();
          renderTerminalOnly(true);
          startTerminalSession(tab.id);
        } else if (id === 'fetch') await runBranchFetch();
        else if (id === 'pull') await runBranchPull(false);
        else if (id === 'push') await runBranchPush(false);
      }
    })();
  });
}


export async function handleNamedAction(action: string, el: HTMLElement): Promise<void> {
  const repo = selectedRepo();
  switch (action) {
    case 'focus-repo-search': {
      if (state.sidebarCollapsed) {
        state.sidebarCollapsed = false;
        lsSet('knit.sidebar.collapsed', '0');
        applySidebarCollapsed();
      }
      const input = document.getElementById('repoSearch') as HTMLInputElement | null;
      input?.focus();
      input?.select();
      return;
    }
    case 'clear-repo-search': {
      state.query = '';
      renderSidebarOnly();
      return;
    }
    case 'clear-commit-search': {
      state.filterQuery = '';
      state.commitIndex = 0;
      resetLogScroll();
      await loadLog();
      const first = state.commitFiles[0];
      if (first) await openCommitDiff(first);
      render();
      return;
    }
    case 'clear-log-filters': {
      state.branchAll = false;
      state.authorFilter = '';
      state.timeFilter = 'all';
      state.fileFilter = null;
      state.filterQuery = '';
      state.pickaxeQuery = '';
      state.pickaxeRegex = false;
      state.commitIndex = 0;
      resetLogScroll();
      await loadLog();
      const first = state.commitFiles[0];
      if (first) await openCommitDiff(first);
      render();
      return;
    }
    case 'branch-push': {
      await runBranchPush(false);
      return;
    }
    case 'open-settings': {
      openSettingsModal();
      return;
    }
    case 'open-reflog': {
      await openReflogModal();
      return;
    }
    case 'open-new-repo': {
      openRepoModal('clone');
      return;
    }
    case 'compare-selected': {
      const commits = visibleCommitList().filter((c) => state.selectedHashes.has(c.hash));
      if (commits.length === 2) await enterCompareMode(commits[0], commits[1]);
      return;
    }
    case 'swap-compare': {
      await swapCompareMode();
      return;
    }
    case 'batch-cherry-pick': {
      await runBatchCherryPick();
      return;
    }
    case 'clear-multi-select': {
      clearMultiSelect();
      return;
    }
    case 'toggle-workspace': {
      state.sidebarCollapsed = !state.sidebarCollapsed;
      lsSet('knit.sidebar.collapsed', state.sidebarCollapsed ? '1' : '0');
      applySidebarCollapsed();
      return;
    }
    case 'change-root': {
      openSettingsModal(true);
      return;
    }
    case 'stage-all': {
      if (!repo) return;
      const paths = Array.from(
        new Set(state.changes.filter((f) => f.group !== 'staged').flatMap((f) => filePaths(f))),
      );
      if (paths.length) await stageFilesBatch(paths, true);
      return;
    }
    case 'unstage-all': {
      if (!repo) return;
      const paths = Array.from(
        new Set(state.changes.filter((f) => f.group === 'staged').flatMap((f) => filePaths(f))),
      );
      if (paths.length) await stageFilesBatch(paths, false);
      return;
    }
    case 'add-root': {
      await addExtraRoot();
      return;
    }
    case 'rescan': {
      await rescan();
      return;
    }
    case 'fetch-all-repos': {
      await runFetchAllRepos();
      return;
    }
    case 'cycle-repo-sort': {
      const order: ('name' | 'recent' | 'dirty')[] = ['name', 'recent', 'dirty'];
      const next = order[(order.indexOf(state.repoSort) + 1) % order.length] ?? 'name';
      state.repoSort = next;
      lsSet('knit.repoSort', next);
      renderSidebarOnly();
      return;
    }
    case 'branch-fetch': {
      await runBranchFetch();
      return;
    }
    case 'branch-pull': {
      await runBranchPull(false);
      return;
    }
    case 'open-branches': {
      await openBranchModal();
      return;
    }
    case 'open-worktrees': {
      await openWorktreeModal();
      return;
    }
    case 'open-commands': {
      const isProtected = Boolean(repo?.branch && (state.host?.protectedBranches ?? ['main', 'master']).includes(repo.branch));
      const align = el.id === 'cmdSearch' ? 'left' : 'right';
      showPopover(el, 'pop-cmd', renderCommandPalette(repo, isProtected, currentCommit()), 360, align);
      return;
    }
    case 'toggle-theme': {
      const next = document.documentElement.dataset.theme === 'dark' ? 'light' : 'dark';
      applyTheme(next);
      return;
    }
    case 'open-changes': {
      await switchTab('changes');
      return;
    }
    case 'expand-diff': {
      openFullDiff(state.tab === 'changes' ? 'worktree' : 'commit');
      return;
    }
    case 'exit-full-diff': {
      closeFullDiff();
      return;
    }
    case 'diff-prev-file': {
      await stepDiffFile(-1);
      return;
    }
    case 'diff-next-file': {
      await stepDiffFile(1);
      return;
    }
    case 'discard-changes': {
      openDiscardModal();
      return;
    }
    case 'worktree-history': {
      const path = el.dataset.path;
      if (path) {
        state.fileFilter = path;
        state.commitIndex = 0;
        resetLogScroll();
        await switchTab('log');
        await loadLog();
        const first = state.commitFiles[0];
        if (first) await openCommitDiff(first);
        render();
      }
      return;
    }
    case 'commit-more': {
      const commit = currentCommit();
      if (!commit) return;
      const rect = el.getBoundingClientRect();
      openCommitContextMenu(commit, Math.round(rect.left), Math.round(rect.bottom + 4));
      return;
    }
    case 'goto-parent': {
      const hash = el.dataset.hash;
      if (!hash) return;
      let idx = visibleCommitList().findIndex((c) => c.hash === hash);
      if (idx < 0) {
        const filtering = Boolean(
          state.filterQuery ||
            state.authorFilter ||
            state.timeFilter !== 'all' ||
            state.fileFilter ||
            state.pickaxeQuery,
        );
        if (filtering) {
          toast('当前有筛选条件，清除筛选后才能跳转到尚未加载的父提交', 'info');
          return;
        }
        let guard = 0;
        while (idx < 0 && state.logHasMore && guard < 30) {
          await loadMoreLog();
          guard += 1;
          idx = visibleCommitList().findIndex((c) => c.hash === hash);
        }
      }
      if (idx < 0) {
        toast(`未在当前历史中找到父提交 ${hash.slice(0, 7)}`);
        return;
      }
      state.compare = null;
      state.selectedHashes.clear();
      state.imagePreview = null;
      state.commitIndex = idx;
      state.filesHash = '';
      renderLogArea();
      document.querySelector(`.commit-row[data-commit="${idx}"]`)?.scrollIntoView({ block: 'nearest' });
      await loadCommitFiles();
      const first = state.commitFiles[0];
      if (first) await openCommitDiff(first);
      render();
      return;
    }
    case 'amend-last-commit': {
      state.amend = true;
      if (!state.msg.trim() && state.commits[0]) {
        state.msg = state.commits[0].subject + (state.commits[0].body ? `\n\n${state.commits[0].body}` : '');
      }
      renderChangesArea();
      document.getElementById('msgBox')?.focus();
      return;
    }
    case 'open-terminal':
    case 'open-terminal-at-commit': {
      state.termOpen = true;
      const tab = ensureTerminalTab();
      renderTerminalOnly(true);
      startTerminalSession(tab.id);
      return;
    }
    case 'new-terminal': {
      state.termOpen = true;
      const tab = addTerminalTab();
      renderTerminalOnly(true);
      startTerminalSession(tab.id);
      return;
    }
    case 'toggle-terminal': {
      state.termOpen = !state.termOpen;
      const tab = state.termOpen ? ensureTerminalTab() : null;
      renderTerminalOnly(state.termOpen);
      if (tab) startTerminalSession(tab.id);
      return;
    }
    case 'clear-terminal': {
      clearActiveTerminal();
      return;
    }
  }
}

export async function runCommandAction(cmd: string): Promise<void> {
  const repo = selectedRepo();
  const commit = currentCommit();
  if (cmd === 'fetch-all') {
    await runFetchAllRepos();
    return;
  }
  if (cmd === 'new-repo') {
    openRepoModal('clone');
    return;
  }
  if (cmd === 'add-root') {
    await addExtraRoot();
    return;
  }
  if (cmd === 'settings') {
    openSettingsModal();
    return;
  }
  if (!repo) return;
  if (cmd === 'branches') {
    await openBranchModal();
  } else if (cmd === 'fetch') {
    await runBranchFetch();
  } else if (cmd === 'pull') {
    await runBranchPull(false);
  } else if (cmd === 'push') {
    await runBranchPush(false);
  } else if (cmd === 'pull-rebase') {
    await runBranchPull(true);
  } else if (cmd === 'reflog') {
    await openReflogModal();
  } else if (cmd === 'worktree') {
    await openWorktreeModal();
  } else if (cmd === 'rebase') {
    await openRebaseModal();
  } else if (cmd === 'reset-soft' || cmd === 'reset-mixed' || cmd === 'reset-hard') {
    if (!commit) return;
    const mode = cmd.replace('reset-', '') as 'soft' | 'mixed' | 'hard';
    const warn =
      mode === 'hard'
        ? `将工作区和暂存区强制重置到 ${commit.shortHash}（已跟踪改动会先保存快照，未跟踪文件冲突时中止）。确定继续？`
        : `将 HEAD 重置到 ${commit.shortHash}（--${mode}）。确定继续？`;
    const ok = await askConfirm(`Reset --${mode}`, warn, mode === 'hard');
    if (!ok) return;
    try {
      await api.resetRepo(repo.path, commit.hash, mode);
      toast(`已 Reset --${mode} 到 ${commit.shortHash}`, 'success');
      await refreshAfterWrite(true);
    } catch (error) {
      report(error);
    }
  } else if (cmd === 'push-force') {
    const ok = await askConfirm(
      'Push --force-with-lease',
      `将向远端强制推送分支 ${repo.branch ?? 'HEAD'}（使用 --force-with-lease 保护）。确定继续？`,
      true,
    );
    if (!ok) return;
    try {
      await api.pushForce(repo.path);
      toast('Force push 完成', 'success');
      await refreshStatus([repo.path]);
    } catch (error) {
      report(error);
    }
  }
}

export async function handleDataAct(act: string): Promise<void> {
  const repo = selectedRepo();
  const commit = currentCommit();

  switch (act) {
    case 'add-extraroot': {
      await addExtraRoot();
      return;
    }
    case 'pickroot':
    case 'picksettingsroot':
    case 'pickclonedir':
    case 'pickinitdir': {
      try {
        const picked = await api.pickRoot();
        if (picked) {
          const targetId =
            act === 'picksettingsroot'
              ? 'setRoot'
              : act === 'pickclonedir'
                ? 'cloneParentDir'
                : act === 'pickinitdir'
                  ? 'initParentDir'
                  : 'rootInput';
          const input = document.getElementById(targetId) as HTMLInputElement | null;
          if (input) input.value = picked;
        }
      } catch (error) {
        report(error);
      }
      return;
    }
    case 'loadmorelog': {
      await loadMoreLog();
      return;
    }
    case 'copy': {
      if (!commit) return;
      try {
        await navigator.clipboard.writeText(commit.hash);
        toast(`已复制 ${commit.shortHash}`, 'success');
      } catch {
        toast(commit.hash);
      }
      return;
    }
    case 'cherry': {
      if (!repo || !commit) return;
      const ok = await askConfirm('Cherry-pick', `将提交 ${commit.shortHash}（${commit.subject}）应用到当前分支？`);
      if (!ok) return;
      try {
        await api.cherryPick(repo.path, commit.hash);
        toast(`已 Cherry-pick ${commit.shortHash}`, 'success');
        await refreshAfterWrite(true);
      } catch (error) {
        report(error);
        await refreshAfterWrite(false);
      }
      return;
    }
    case 'revert': {
      if (!repo || !commit) return;
      const ok = await askConfirm('Revert', `创建新提交回滚 ${commit.shortHash}（${commit.subject}）？`, true);
      if (!ok) return;
      try {
        await api.revert(repo.path, commit.hash);
        toast(`已回滚 ${commit.shortHash}`, 'success');
        await refreshAfterWrite(true);
      } catch (error) {
        report(error);
        // Revert conflicts leave REVERT_HEAD and staged conflicts behind.
        await refreshAfterWrite(false);
      }
      return;
    }
    case 'rebase': {
      await openRebaseModal();
      return;
    }
    case 'patch': {
      if (!repo || !commit) return;
      try {
        const res = await api.createPatch(repo.path, commit.hash);
        toast(`已导出补丁到 Shelf：${basenameOf(res.file)}`, 'success');
      } catch (error) {
        report(error);
      }
      return;
    }
    case 'ignorews': {
      state.ignoreWhitespace = !state.ignoreWhitespace;
      if (repo) saveUi(repo.id, { diffMode: state.diffMode, ignoreWhitespace: state.ignoreWhitespace });
      const isWorktree = state.fullDiff ? state.fullDiffSource === 'worktree' : state.tab === 'changes';
      if (isWorktree) {
        const file = state.changes.find((f) => changeKey(f) === state.selectedChangeKey);
        if (file) await loadChangeDiff(file);
      } else if (state.selectedFile) {
        await openCommitDiff(state.selectedFile);
      }
      return;
    }
    case 'blame': {
      if (state.blame) {
        state.blame = null;
        if (state.fullDiff) renderFullDiffOnly();
        else if (state.tab === 'changes') renderChangesArea();
        else renderDetailsArea();
        return;
      }
      const isWorktree = state.fullDiff ? state.fullDiffSource === 'worktree' : state.tab === 'changes';
      const file = isWorktree
        ? state.changes.find((f) => changeKey(f) === state.selectedChangeKey) ?? null
        : state.selectedFile;
      if (file) {
        await openBlameFor(file.path, isWorktree ? '' : commit?.hash ?? '');
      }
      return;
    }
    case 'blame-back': {
      state.blame = null;
      if (state.fullDiff) renderFullDiffOnly();
      else if (state.tab === 'changes') renderChangesArea();
      else renderDetailsArea();
      return;
    }
    case 'blame-more': {
      await loadMoreBlame();
      return;
    }
    case 'locate': {
      if (!repo) return;
      const isWorktree = state.fullDiff ? state.fullDiffSource === 'worktree' : state.tab === 'changes';
      const file = isWorktree
        ? state.changes.find((f) => changeKey(f) === state.selectedChangeKey) ?? null
        : state.selectedFile;
      if (!file) return;
      try {
        if (isWorktree) {
          await api.openFile(`${repo.path}/${file.path}`, 0);
        } else if (commit) {
          const temp = await api.openTemp(repo.path, commit.hash, file.path);
          await api.openFile(temp.path, 0);
        }
      } catch (error) {
        report(error);
      }
      return;
    }
    case 'loadall': {
      const isWorktree = state.fullDiff ? state.fullDiffSource === 'worktree' : state.tab === 'changes';
      const cur = isWorktree ? state.changeDiff : state.diff;
      if (!cur) return;
      try {
        const full = await api.fullDiff(cur);
        if (isWorktree) state.changeDiff = full;
        else state.diff = full;
        if (state.fullDiff) renderFullDiffOnly();
        else if (isWorktree) renderChangesArea();
        else renderDetailsArea();
      } catch (error) {
        report(error);
      }
      return;
    }
    case 'rebase-continue': {
      await runRebaseOp('continue');
      return;
    }
    case 'rebase-skip': {
      await runRebaseOp('skip');
      return;
    }
    case 'rebase-abort': {
      await runRebaseOp('abort');
      return;
    }
    case 'merge-abort': {
      await runMergeAbort();
      return;
    }
    case 'refresh-console': {
      try {
        const res = await api.console();
        state.console = res.commands;
        renderAuxArea();
      } catch (error) {
        report(error);
      }
      return;
    }
    case 'stash-push': {
      if (!repo) return;
      try {
        const res = await api.shelfStashPush(repo.path);
        toast(`已 Stash 当前改动（${res.message}）`, 'success');
        await refreshAfterWrite(false);
        await loadShelf();
        render();
      } catch (error) {
        report(error);
      }
      return;
    }
    case 'shelfsave': {
      if (!repo) return;
      try {
        const res = await api.shelfSave(repo.path);
        toast(`已保存到 Shelf：${basenameOf(res.file)}`, 'success');
        await loadShelf();
        renderAuxArea();
      } catch (error) {
        report(error);
      }
      return;
    }
    case 'shelfimport': {
      if (!repo) return;
      try {
        const source = await api.pickPatch();
        if (!source) return;
        const res = await api.shelfImport(repo.path, source);
        toast(`已导入补丁：${basenameOf(res.file)}`, 'success');
        await loadShelf();
        renderAuxArea();
      } catch (error) {
        report(error);
      }
      return;
    }
  }
}
