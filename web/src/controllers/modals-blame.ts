// Settings, Reflog, Clone/Init, Interactive Rebase, Worktree, and Blame controllers.

import { api } from '../api';
import { basenameOf } from '../views/icons';
import { currentCommit, selectedRepo, state, updateRepo } from '../state';
import { applyTheme, closePopover, toast } from '../ui-feedback';
import {
  askConfirm,
  closeModal,
  render,
  renderChangesArea,
  renderDetailsArea,
  renderFullDiffOnly,
  renderModal,
  report,
} from '../render';
import { refreshAfterWrite, rescan, selectRepo, switchTab } from './loader';

// --- settings, reflog, clone/init modals ----------------------------------

export function openSettingsModal(focusWorkspace = false): void {
  if (!state.host) return;
  closePopover();
  state.modal = { kind: 'settings', saving: false };
  renderModal();
  if (focusWorkspace) {
    document.getElementById('settingsWorkspace')?.scrollIntoView({ block: 'start' });
    (document.getElementById('setRoot') as HTMLInputElement | null)?.focus();
  }
}

export async function saveSettingsFromModal(): Promise<void> {
  const host = state.host;
  if (!host) return;
  const prevRoot = host.root;
  const prevDepth = host.scanDepth;
  const prevGlobs = host.excludeGlobs;
  const prevExtraRoots = host.extraRoots ?? [];
  const prevExcluded = state.excluded;
  const root = (document.getElementById('setRoot') as HTMLInputElement | null)?.value.trim() || prevRoot;
  const depthRaw = Number((document.getElementById('setDepth') as HTMLInputElement | null)?.value ?? host.scanDepth);
  const scanDepth = Math.max(1, Math.min(8, Number.isFinite(depthRaw) ? depthRaw : host.scanDepth));
  const excludeGlobs = ((document.getElementById('setGlobs') as HTMLInputElement | null)?.value ?? '')
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean);
  const extraRoots = Array.from(document.querySelectorAll<HTMLElement>('#setExtraRootsList [data-extra-root-path]'))
    .map((el) => el.dataset.extraRootPath ?? '')
    .filter(Boolean);
  const excludedRepos = Array.from(document.querySelectorAll<HTMLElement>('#setExcludedList [data-excluded-repo-path]'))
    .map((el) => el.dataset.excludedRepoPath ?? '')
    .filter(Boolean);
  const protectedBranches = ((document.getElementById('setProtected') as HTMLInputElement | null)?.value ?? '')
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean);
  const theme = ((document.getElementById('setTheme') as HTMLSelectElement | null)?.value ?? 'light') as 'light' | 'dark';
  const diffMode = ((document.getElementById('setDiffMode') as HTMLSelectElement | null)?.value ?? 'split') as
    | 'split'
    | 'unified';
  const editorCmd = (document.getElementById('setEditorCmd') as HTMLInputElement | null)?.value.trim() ?? '';
  const editorArgs = ((document.getElementById('setEditorArgs') as HTMLInputElement | null)?.value ?? '')
    .split(/\s+/)
    .filter(Boolean);
  const termShell = (document.getElementById('setTermShell') as HTMLInputElement | null)?.value.trim() ?? '';
  const termArgs = ((document.getElementById('setTermArgs') as HTMLInputElement | null)?.value ?? '')
    .split(/\s+/)
    .filter(Boolean);
  const confirmDangerous = Boolean((document.getElementById('setConfirmDangerous') as HTMLInputElement | null)?.checked);
  const allowNoVerify = Boolean((document.getElementById('setAllowNoVerify') as HTMLInputElement | null)?.checked);

  state.modal = { kind: 'settings', saving: true };
  const saveBtn = document.getElementById('saveSettingsBtn') as HTMLButtonElement | null;
  if (saveBtn) {
    saveBtn.disabled = true;
    saveBtn.textContent = '保存中…';
  }
  try {
    const res = await api.saveSettings({
      root,
      extraRoots,
      scanDepth,
      excludeGlobs,
      diffMode,
      editor: { command: editorCmd, args: editorArgs },
      terminal: { shell: termShell, args: termArgs },
      protectedBranches,
      confirmDangerous,
      allowNoVerify,
    });
    if (!res.ok) throw new Error(res.error || '保存设置失败');
    const exclRes = await api.setExclusions(excludeGlobs, excludedRepos);
    if (!exclRes.ok) throw new Error(exclRes.error || '保存排除仓库设置失败');
    const nextHost = res.state ?? {
      ...host,
      root,
      extraRoots,
      scanDepth,
      excludeGlobs,
      diffMode,
      editor: { command: editorCmd, args: editorArgs },
      terminal: { shell: termShell, args: termArgs },
      protectedBranches,
      confirmDangerous,
      allowNoVerify,
    };
    state.host = { ...nextHost, extraRoots, excludeRepos: excludedRepos };
    state.excluded = excludedRepos;
    if (!allowNoVerify) state.noVerify = false;
    state.diffMode = diffMode;
    applyTheme(theme);
    closeModal();
    toast('设置已保存', 'success');
    const joined = (list: string[]): string => list.join('\u0000');
    const workspaceChanged =
      root !== prevRoot ||
      scanDepth !== prevDepth ||
      joined(excludeGlobs) !== joined(prevGlobs) ||
      joined(extraRoots) !== joined(prevExtraRoots) ||
      joined(excludedRepos) !== joined(prevExcluded);
    if (workspaceChanged) {
      await rescan();
    } else {
      render();
    }
  } catch (error) {
    state.modal = { kind: 'settings', saving: false };
    if (saveBtn) {
      saveBtn.disabled = false;
      saveBtn.textContent = '保存设置';
    }
    report(error);
  }
}

export async function openReflogModal(): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  closePopover();
  state.reflog = { entries: [], loading: true, busy: false, selected: 0 };
  state.modal = { kind: 'reflog' };
  renderModal();
  try {
    const res = await api.reflog(repo.path, 100);
    if (!state.reflog) return;
    state.reflog = { entries: res.entries, loading: false, busy: false, selected: 0 };
    renderModal();
  } catch (error) {
    closeModal();
    report(error);
  }
}

export async function resetFromReflog(hash: string, mode: 'soft' | 'mixed' | 'hard'): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  const warn =
    mode === 'hard'
      ? `确定将 HEAD、暂存区与工作区强制重置到 ${hash.slice(0, 7)}？（已跟踪改动会先保存快照，未跟踪文件冲突时中止）`
      : `确定执行 git reset --${mode} ${hash.slice(0, 7)}？`;
  const ok = await askConfirm(`Reflog 恢复（--${mode}）`, warn, mode === 'hard');
  if (!ok) {
    await openReflogModal();
    return;
  }
  try {
    await api.resetRepo(repo.path, hash, mode);
    toast(`已回退到 ${hash.slice(0, 7)}（--${mode}）`, 'success');
    await refreshAfterWrite(true);
  } catch (error) {
    report(error);
  }
}

export function openRepoModal(tab: 'clone' | 'init' = 'clone'): void {
  closePopover();
  state.repoModal = { tab, busy: false };
  state.modal = { kind: 'repo' };
  renderModal();
}

export async function runCloneFromModal(): Promise<void> {
  if (!state.repoModal) return;
  const url = (document.getElementById('cloneUrl') as HTMLInputElement | null)?.value.trim() ?? '';
  const parentDir = (document.getElementById('cloneParentDir') as HTMLInputElement | null)?.value.trim() ?? '';
  const folderName = (document.getElementById('cloneFolderName') as HTMLInputElement | null)?.value.trim() ?? '';
  if (!url) {
    toast('请输入要克隆的仓库 URL', 'error');
    return;
  }
  state.repoModal.busy = true;
  renderModal();
  try {
    const res = await api.repoClone(url, parentDir, folderName);
    closeModal();
    toast(`克隆成功：${basenameOf(res.path)}`, 'success');
    await rescan();
    if (state.repos.some((r) => r.path === res.path)) {
      await selectRepo(res.path);
    }
  } catch (error) {
    if (state.repoModal) state.repoModal.busy = false;
    renderModal();
    report(error);
  }
}

export async function runInitFromModal(): Promise<void> {
  if (!state.repoModal) return;
  const dir = (document.getElementById('initParentDir') as HTMLInputElement | null)?.value.trim() ?? '';
  const name = (document.getElementById('initName') as HTMLInputElement | null)?.value.trim() ?? '';
  const branch = (document.getElementById('initBranch') as HTMLInputElement | null)?.value.trim() || 'main';
  if (!dir && !name) {
    toast('请填写父目录或仓库名', 'error');
    return;
  }
  state.repoModal.busy = true;
  renderModal();
  try {
    const res = await api.repoInit(dir, name, branch);
    closeModal();
    toast(`已初始化仓库：${basenameOf(res.path)}`, 'success');
    await rescan();
    if (state.repos.some((r) => r.path === res.path)) {
      await selectRepo(res.path);
    }
  } catch (error) {
    if (state.repoModal) state.repoModal.busy = false;
    renderModal();
    report(error);
  }
}


export async function openRebaseModal(): Promise<void> {
  const repo = selectedRepo();
  const commit = currentCommit();
  if (!repo || !commit) {
    toast('先选择一个作为变基基点的提交');
    return;
  }
  try {
    const plan = await api.rebasePlan(repo.path, commit.hash);
    if (!plan.commits.length) {
      toast('当前选中的提交就是 HEAD，请选择更早的提交作为基点');
      return;
    }
    state.rebase = { onto: plan.onto, items: plan.commits, busy: false };
    state.modal = { kind: 'rebase' };
    renderModal();
  } catch (error) {
    report(error);
  }
}


export async function runRebaseStart(): Promise<void> {
  const repo = selectedRepo();
  if (!repo || !state.rebase) return;
  state.rebase.busy = true;
  renderModal();
  try {
    const res = await api.rebaseStart(repo.path, state.rebase.onto, state.rebase.items);
    state.rebaseState = res.state;
    closeModal();
    if (res.conflict) {
      toast('变基遇到冲突：请在 Changes 解决冲突后点「继续变基」', 'error');
      await switchTab('changes');
    } else {
      toast('交互式变基已完成', 'success');
      await refreshAfterWrite(true);
    }
  } catch (error) {
    if (state.rebase) state.rebase.busy = false;
    renderModal();
    report(error);
  }
}

export async function runRebaseOp(op: 'continue' | 'abort' | 'skip'): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  try {
    const res = await api.rebaseAction(repo.path, op);
    state.rebaseState = res.state;
    if (res.conflict) {
      toast('仍有冲突待解决', 'error');
      await switchTab('changes');
    } else {
      toast(op === 'abort' ? '已中止变基' : op === 'skip' ? '已跳过当前提交' : '变基已完成', 'success');
      await refreshAfterWrite(true);
    }
  } catch (error) {
    report(error);
  }
}

export async function openWorktreeModal(): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  closePopover();
  state.worktree = { items: [], busy: true };
  state.modal = { kind: 'worktree' };
  renderModal();
  try {
    const res = await api.worktreeList(repo.path);
    if (!state.worktree) return;
    state.worktree = { items: res.worktrees, busy: false };
    renderModal();
  } catch (error) {
    closeModal();
    report(error);
  }
}

export async function openWorktreeInKnit(wtPath: string): Promise<void> {
  if (!wtPath) return;
  try {
    const res = await api.status([wtPath]);
    const wtRepo = res.repos[0];
    if (wtRepo) {
      if (state.repos.some((r) => r.path === wtRepo.path)) {
        updateRepo(wtRepo);
      } else {
        state.repos.push(wtRepo);
      }
      closeModal();
      await selectRepo(wtRepo.path);
      toast(`已切换到 worktree：${wtRepo.branch ?? wtRepo.name}`, 'success');
    } else {
      toast('无法读取该 worktree 状态', 'error');
    }
  } catch (error) {
    report(error);
  }
}

export async function removeWorktreeAndSync(wtPath: string): Promise<void> {
  const repo = selectedRepo();
  if (!repo || !wtPath) return;
  const hostRepoPath = repo.worktreeOf || repo.path;
  const ok = await askConfirm('移除 Worktree', `确定移除 worktree：\n${wtPath}？`, true);
  if (!ok) {
    await openWorktreeModal();
    return;
  }
  try {
    await api.worktreeRemove(hostRepoPath, wtPath);
    state.repos = state.repos.filter((r) => r.path !== wtPath);
    toast('已移除 worktree', 'success');
    if (state.selectedPath === wtPath) {
      closeModal();
      const fallback = state.repos.find((r) => r.path === hostRepoPath)?.path ?? state.repos[0]?.path ?? '';
      if (fallback) await selectRepo(fallback);
      render();
      return;
    }
  } catch (error) {
    report(error);
  }
  await openWorktreeModal();
  render();
}

export async function createWorktreeFromForm(): Promise<void> {
  const repo = selectedRepo();
  if (!repo || !state.worktree) return;
  const branchInput = document.getElementById('wtBranch') as HTMLInputElement | null;
  const startInput = document.getElementById('wtStart') as HTMLInputElement | null;
  const dirInput = document.getElementById('wtDir') as HTMLInputElement | null;
  const branch = branchInput?.value.trim() ?? '';
  if (!branch) {
    toast('请输入新分支名', 'error');
    return;
  }
  const startPoint = startInput?.value.trim() || 'HEAD';
  const dir = dirInput?.value.trim() || '';
  state.worktree.busy = true;
  renderModal();
  try {
    const res = await api.worktreeAdd(repo.path, branch, startPoint, dir);
    const st = await api.status([res.path]).catch(() => null);
    const createdRepo = st?.repos[0];
    if (createdRepo) {
      if (state.repos.some((r) => r.path === createdRepo.path)) updateRepo(createdRepo);
      else state.repos.push(createdRepo);
    }
    toast(`已创建 worktree（${res.handId}）：可在侧栏或点击「在 Knit 中查看」切换`, 'success');
    const list = await api.worktreeList(repo.path);
    if (state.worktree) state.worktree = { items: list.worktrees, busy: false };
    render();
    renderModal();
  } catch (error) {
    if (state.worktree) state.worktree.busy = false;
    renderModal();
    report(error);
  }
}

export async function openBlameFor(filePath: string, rev = ''): Promise<void> {
  const repo = selectedRepo();
  if (!repo || !filePath) return;
  state.blame = { path: filePath, rev, lines: [], nextLine: 1, hasMore: false, loading: true, ms: 0 };
  if (state.fullDiff) renderFullDiffOnly();
  else if (state.tab === 'changes') renderChangesArea();
  else renderDetailsArea();

  try {
    const res = await api.blame(repo.path, filePath, rev, 1, 2000);
    if (!state.blame || state.blame.path !== filePath) return;
    state.blame = {
      path: filePath,
      rev,
      lines: res.lines,
      nextLine: res.nextLine,
      hasMore: res.hasMore,
      loading: false,
      ms: res.ms,
    };
  } catch (error) {
    state.blame = null;
    report(error);
  }
  if (state.fullDiff) renderFullDiffOnly();
  else if (state.tab === 'changes') renderChangesArea();
  else renderDetailsArea();
}

export async function loadMoreBlame(): Promise<void> {
  const repo = selectedRepo();
  const b = state.blame;
  if (!repo || !b || !b.hasMore || b.loading) return;
  b.loading = true;
  try {
    const res = await api.blame(repo.path, b.path, b.rev, b.nextLine, 2000);
    if (state.blame !== b) return;
    b.lines = [...b.lines, ...res.lines];
    b.nextLine = res.nextLine;
    b.hasMore = res.hasMore;
    b.ms += res.ms;
  } catch (error) {
    report(error);
  } finally {
    b.loading = false;
    if (state.fullDiff) renderFullDiffOnly();
    else if (state.tab === 'changes') renderChangesArea();
    else renderDetailsArea();
  }
}
