// Branch, tag, remote, fetch/pull/push, multi-commit compare, and batch cherry-pick.

import { api } from '../api';
import type { Commit, RemoteInfo } from '../types';
import type { BranchModalTab } from '../views/branch';
import { selectedRepo, state, visibleCommitList } from '../state';
import { closePopover, toast } from '../ui-feedback';
import {
  askConfirm,
  closeModal,
  render,
  renderDetailsArea,
  renderLogArea,
  renderModal,
  renderTopBarState,
  report,
} from '../render';
import {
  loadCommitFiles,
  loadLog,
  openCommitDiff,
  refreshAfterWrite,
  refreshStatus,
  switchTab,
} from './loader';

// --- daily branch & remote operations -------------------------------------

export async function runBranchFetch(): Promise<void> {
  const repo = selectedRepo();
  if (!repo || state.remoteBusy) return;
  state.remoteBusy = 'fetch';
  if (state.branchModal) state.branchModal.busy = true;
  renderTopBarState();
  renderModal();
  try {
    await api.branchFetch(repo.path);
    toast(`Fetch 完成 · ${repo.name}`, 'success');
    await refreshStatus([repo.path]);
    if (state.branchModal) {
      const res = await api.logRefs(repo.path);
      state.branchModal.refs = res.refs;
    }
    await loadLog();
    render();
  } catch (error) {
    report(error);
  } finally {
    state.remoteBusy = null;
    if (state.branchModal) state.branchModal.busy = false;
    renderTopBarState();
    renderModal();
  }
}

export async function runBranchPull(rebase = false): Promise<void> {
  const repo = selectedRepo();
  if (!repo || state.remoteBusy) return;
  state.remoteBusy = 'pull';
  if (state.branchModal) state.branchModal.busy = true;
  renderTopBarState();
  renderModal();
  try {
    const res = await api.branchPull(repo.path, rebase);
    if (res.conflict) {
      toast('Pull 遇到合并冲突，请在 Changes 中解决', 'error');
      closeModal();
      await refreshAfterWrite(true);
      await switchTab('changes');
    } else {
      toast(rebase ? 'Pull --rebase 完成' : 'Pull 完成', 'success');
      if (state.branchModal) {
        const refs = await api.logRefs(repo.path);
        state.branchModal.refs = refs.refs;
      }
      await refreshAfterWrite(true);
    }
  } catch (error) {
    report(error);
  } finally {
    state.remoteBusy = null;
    if (state.branchModal) state.branchModal.busy = false;
    renderTopBarState();
    renderModal();
  }
}

export async function runBranchPush(includeTags = false): Promise<void> {
  const repo = selectedRepo();
  if (!repo || state.remoteBusy) return;
  state.remoteBusy = 'push';
  if (state.branchModal) state.branchModal.busy = true;
  renderTopBarState();
  renderModal();
  try {
    await api.branchPush(repo.path, includeTags);
    toast(includeTags ? `已推送分支与标签 · ${repo.name}` : `Push 完成 · ${repo.name}`, 'success');
    await refreshStatus([repo.path]);
    if (state.branchModal) {
      const [refs, remotes] = await Promise.all([api.logRefs(repo.path), api.remoteList(repo.path)]);
      state.branchModal.refs = refs.refs;
      state.branchModal.remotes = remotes.remotes;
    }
    await loadLog();
    render();
  } catch (error) {
    report(error);
  } finally {
    state.remoteBusy = null;
    if (state.branchModal) state.branchModal.busy = false;
    renderTopBarState();
    renderModal();
  }
}

export async function openBranchModal(tab: BranchModalTab = 'branches'): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  closePopover();
  state.branchModal = { tab, refs: [], remotes: [], busy: true, filter: '', editingRemote: null };
  state.modal = { kind: 'branch' };
  renderModal();
  try {
    const [refsRes, remotesRes] = await Promise.all([
      api.logRefs(repo.path),
      api.remoteList(repo.path).catch(() => ({ remotes: [] as RemoteInfo[] })),
    ]);
    if (!state.branchModal) return;
    state.branchModal.refs = refsRes.refs;
    state.branchModal.remotes = remotesRes.remotes;
    state.branchModal.busy = false;
    renderModal();
  } catch (error) {
    closeModal();
    report(error);
  }
}

export async function createTagFromModal(): Promise<void> {
  const repo = selectedRepo();
  if (!repo || !state.branchModal) return;
  const nameEl = document.getElementById('tagNewName') as HTMLInputElement | null;
  const targetEl = document.getElementById('tagNewTarget') as HTMLInputElement | null;
  const msgEl = document.getElementById('tagNewMsg') as HTMLInputElement | null;
  const name = nameEl?.value.trim() ?? '';
  if (!name) {
    toast('请输入标签名', 'error');
    nameEl?.focus();
    return;
  }
  const target = targetEl?.value.trim() || 'HEAD';
  const msg = msgEl?.value.trim() ?? '';
  state.branchModal.busy = true;
  renderModal();
  try {
    await api.tagCreate(repo.path, name, target, msg);
    toast(`已创建标签 ${name}`, 'success');
    const refs = await api.logRefs(repo.path);
    if (state.branchModal) {
      state.branchModal.refs = refs.refs;
      state.branchModal.busy = false;
    }
    await refreshAfterWrite(true);
    renderModal();
  } catch (error) {
    if (state.branchModal) state.branchModal.busy = false;
    renderModal();
    report(error);
  }
}

export async function deleteTagTarget(name: string): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  const ok = await askConfirm('删除标签', `确定删除本地标签 ${name}？`, true);
  if (!ok) {
    await openBranchModal('tags');
    return;
  }
  try {
    await api.tagDelete(repo.path, name, false);
    toast(`已删除标签 ${name}`, 'success');
    await openBranchModal('tags');
    await refreshAfterWrite(true);
  } catch (error) {
    report(error);
    await openBranchModal('tags');
  }
}

export async function pushTagTarget(name: string): Promise<void> {
  const repo = selectedRepo();
  if (!repo || !state.branchModal) return;
  state.branchModal.busy = true;
  renderModal();
  try {
    await api.tagPush(repo.path, name);
    toast(`已推送标签 ${name} 到 origin`, 'success');
  } catch (error) {
    report(error);
  } finally {
    if (state.branchModal) state.branchModal.busy = false;
    renderModal();
  }
}

export async function addRemoteFromModal(): Promise<void> {
  const repo = selectedRepo();
  if (!repo || !state.branchModal) return;
  const nameEl = document.getElementById('rmNewName') as HTMLInputElement | null;
  const urlEl = document.getElementById('rmNewUrl') as HTMLInputElement | null;
  const name = nameEl?.value.trim() ?? '';
  const url = urlEl?.value.trim() ?? '';
  if (!name || !url) {
    toast('请输入远端名称和 URL', 'error');
    return;
  }
  state.branchModal.busy = true;
  renderModal();
  try {
    await api.remoteAdd(repo.path, name, url);
    toast(`已添加远端 ${name}`, 'success');
    const res = await api.remoteList(repo.path);
    if (state.branchModal) {
      state.branchModal.remotes = res.remotes;
      state.branchModal.busy = false;
    }
    renderModal();
  } catch (error) {
    if (state.branchModal) state.branchModal.busy = false;
    renderModal();
    report(error);
  }
}

export async function saveRemoteUrl(name: string): Promise<void> {
  const repo = selectedRepo();
  if (!repo || !state.branchModal) return;
  const urlEl = document.getElementById('rmEditUrl') as HTMLInputElement | null;
  const url = urlEl?.value.trim() ?? '';
  if (!url) {
    toast('URL 不能为空', 'error');
    return;
  }
  state.branchModal.busy = true;
  renderModal();
  try {
    await api.remoteSetUrl(repo.path, name, url);
    toast(`已更新远端 ${name} 地址`, 'success');
    const res = await api.remoteList(repo.path);
    if (state.branchModal) {
      state.branchModal.remotes = res.remotes;
      state.branchModal.editingRemote = null;
      state.branchModal.busy = false;
    }
    renderModal();
  } catch (error) {
    if (state.branchModal) state.branchModal.busy = false;
    renderModal();
    report(error);
  }
}

export async function removeRemoteTarget(name: string): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  const ok = await askConfirm('删除远端', `确定移除远端配置 ${name}？`, true);
  if (!ok) {
    await openBranchModal('remotes');
    return;
  }
  try {
    await api.remoteRemove(repo.path, name);
    toast(`已移除远端 ${name}`, 'success');
    await openBranchModal('remotes');
  } catch (error) {
    report(error);
    await openBranchModal('remotes');
  }
}


// --- multi-select commits, range compare & batch cherry-pick --------------

export async function enterCompareMode(a: Commit, b: Commit): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  // Order chronologically: older as base, newer as head
  const [base, head] = a.committedAt <= b.committedAt ? [a, b] : [b, a];
  state.compare = { base, head };
  state.selectedFile = null;
  state.diff = null;
  state.imagePreview = null;
  state.blame = null;
  state.busy = '读取文件列表…';
  renderDetailsArea();
  try {
    const files = await api.compareFiles(repo.path, base.hash, head.hash);
    state.commitFiles = files;
    state.selectedFile = files[0] ?? null;
    state.busy = null;
    renderDetailsArea();
    if (state.selectedFile) await openCommitDiff(state.selectedFile);
  } catch (error) {
    state.busy = null;
    report(error);
    renderDetailsArea();
  }
}

export async function swapCompareMode(): Promise<void> {
  if (!state.compare) return;
  const { base, head } = state.compare;
  state.compare = { base: head, head: base };
  const repo = selectedRepo();
  if (!repo) return;
  state.busy = '读取文件列表…';
  renderDetailsArea();
  try {
    const files = await api.compareFiles(repo.path, state.compare.base.hash, state.compare.head.hash);
    state.commitFiles = files;
    state.selectedFile = files[0] ?? null;
    state.busy = null;
    renderDetailsArea();
    if (state.selectedFile) await openCommitDiff(state.selectedFile);
  } catch (error) {
    state.busy = null;
    report(error);
  }
}

export function clearMultiSelect(): void {
  state.selectedHashes.clear();
  const wasCompare = state.compare !== null;
  state.compare = null;
  if (wasCompare) {
    state.filesHash = '';
    void loadCommitFiles().then(() => {
      const first = state.commitFiles[0];
      if (first) void openCommitDiff(first);
      render();
    });
  } else {
    renderLogArea();
  }
}

export async function runBatchCherryPick(): Promise<void> {
  const repo = selectedRepo();
  if (!repo || state.selectedHashes.size < 2) return;
  // Apply oldest -> newest so commits replay cleanly
  const picked = visibleCommitList()
    .filter((c) => state.selectedHashes.has(c.hash))
    .reverse();
  if (!picked.length) return;
  const ok = await askConfirm(
    `批量 Cherry-pick（${picked.length} 个提交）`,
    `将按时间从早到晚依次 cherry-pick 以下提交到 ${repo.branch ?? 'HEAD'}：\n` +
      picked.map((c) => `• ${c.shortHash} ${c.subject}`).join('\n'),
  );
  if (!ok) return;
  try {
    await api.cherryPickMany(
      repo.path,
      picked.map((c) => c.hash),
    );
    toast(`已批量 Cherry-pick ${picked.length} 个提交`, 'success');
    state.selectedHashes.clear();
    state.compare = null;
    await refreshAfterWrite(true);
  } catch (error) {
    report(error);
    await refreshAfterWrite(true);
  }
}

export async function createBranchFromModal(): Promise<void> {
  const repo = selectedRepo();
  if (!repo || !state.branchModal) return;
  const nameEl = document.getElementById('bmNewName') as HTMLInputElement | null;
  const startEl = document.getElementById('bmNewStart') as HTMLInputElement | null;
  const coEl = document.getElementById('bmNewCheckout') as HTMLInputElement | null;
  const name = nameEl?.value.trim() ?? '';
  if (!name) {
    toast('请输入新分支名', 'error');
    nameEl?.focus();
    return;
  }
  const startPoint = startEl?.value.trim() || 'HEAD';
  const checkout = coEl ? coEl.checked : true;
  state.branchModal.busy = true;
  renderModal();
  try {
    await api.branchCreate(repo.path, name, startPoint, checkout);
    toast(checkout ? `已新建并切换到 ${name}` : `已新建分支 ${name}`, 'success');
    const refs = await api.logRefs(repo.path);
    if (state.branchModal) {
      state.branchModal.refs = refs.refs;
      state.branchModal.busy = false;
    }
    await refreshAfterWrite(true);
    renderModal();
  } catch (error) {
    if (state.branchModal) state.branchModal.busy = false;
    renderModal();
    report(error);
  }
}

export async function checkoutBranchTarget(target: string): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  if (state.branchModal) {
    state.branchModal.busy = true;
    renderModal();
  }
  try {
    await api.branchCheckout(repo.path, target);
    toast(`已切换到分支 ${target}`, 'success');
    closeModal();
    await refreshAfterWrite(true);
  } catch (error) {
    if (state.branchModal) {
      state.branchModal.busy = false;
      renderModal();
    }
    report(error);
  }
}

export async function mergeBranchTarget(target: string): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  if (state.branchModal) {
    state.branchModal.busy = true;
    renderModal();
  }
  try {
    const res = await api.branchMerge(repo.path, target);
    closeModal();
    if (res.conflict) {
      toast(`合并 ${target} 遇到冲突，请在 Changes 中解决`, 'error');
      await refreshAfterWrite(true);
      await switchTab('changes');
    } else {
      toast(`已合并 ${target} 到 ${repo.branch ?? 'HEAD'}`, 'success');
      await refreshAfterWrite(true);
    }
  } catch (error) {
    if (state.branchModal) {
      state.branchModal.busy = false;
      renderModal();
    }
    report(error);
  }
}

export async function deleteBranchTarget(name: string): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  const ok = await askConfirm('删除本地分支', `确定删除本地分支 ${name}？`, true);
  if (!ok) {
    await openBranchModal();
    return;
  }
  try {
    await api.branchDelete(repo.path, name, false);
    toast(`已删除分支 ${name}`, 'success');
    await openBranchModal();
    await refreshAfterWrite(true);
  } catch (error) {
    const msg = error instanceof Error ? error.message : String(error);
    if (msg.includes('not fully merged') || msg.includes('未完全合并')) {
      const force = await askConfirm(
        '强制删除未合并分支',
        `分支 ${name} 尚未完全合并到当前分支。\n确定使用 git branch -D 强制删除吗？`,
        true,
      );
      if (force) {
        try {
          await api.branchDelete(repo.path, name, true);
          toast(`已强制删除分支 ${name}`, 'success');
          await openBranchModal();
          await refreshAfterWrite(true);
          return;
        } catch (err2) {
          report(err2);
        }
      }
      await openBranchModal();
      return;
    }
    report(error);
    await openBranchModal();
  }
}

export async function runMergeAbort(): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  const ok = await askConfirm('中止合并', '确定执行 git merge --abort，取消当前合并并还原工作区？', true);
  if (!ok) return;
  try {
    await api.branchMergeAbort(repo.path);
    toast('已中止合并', 'success');
    await refreshAfterWrite(true);
  } catch (error) {
    report(error);
  }
}
