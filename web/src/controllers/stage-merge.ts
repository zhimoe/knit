// File/hunk/line staging, discard snapshots, commit submission, and 3-pane merge.

import { api } from '../api';
import { clearDraft, pushMessageHistory } from '../draft';
import { stagedFiles } from '../views/changes';
import { buildHunkPatch, buildLinesPatch, lineSelectKey } from '../views/diff';
import {
  autoChoice,
  blockCount,
  hasConflictMarkers,
  parseMergeLines,
  resolvedContent,
  unresolvedCount,
  type MergeChoice,
} from '../views/merge';
import { changeKey } from '../views/util';
import { discardPlan, discardSummary } from '../discard';
import { selectedRepo, state } from '../state';
import { toast } from '../ui-feedback';
import {
  askConfirm,
  closeModal,
  render,
  renderChangesArea,
  renderFullDiffOnly,
  renderModal,
  report,
} from '../render';
import { loadShelf, refreshAfterWrite } from './loader';

export async function stageFilesBatch(paths: string[], staged: boolean): Promise<void> {
  const repo = selectedRepo();
  if (!repo || !paths.length) return;
  try {
    await api.stageFiles(repo.path, paths, staged);
    await refreshAfterWrite(false);
  } catch (error) {
    report(error);
  }
}

export async function stageHunkAt(index: number): Promise<void> {
  const repo = selectedRepo();
  const file = state.changes.find((item) => changeKey(item) === state.selectedChangeKey);
  if (!repo || !file || !state.changeDiff) return;
  const hunk = state.changeDiff.hunks[index];
  if (!hunk) return;
  if (file.status === 'R' || file.status === 'C') {
    toast('重命名/复制的文件请用整文件暂存');
    return;
  }
  const patch = buildHunkPatch(file, hunk);
  try {
    await api.stageHunk(repo.path, patch, file.group === 'staged');
    state.selectedDiffLines.clear();
    toast(file.group === 'staged' ? '已撤销暂存该块' : '已暂存该代码块', 'success');
    await refreshAfterWrite(false);
  } catch (error) {
    report(error);
  }
}

export async function discardHunkAt(index: number): Promise<void> {
  const repo = selectedRepo();
  const file = state.changes.find((item) => changeKey(item) === state.selectedChangeKey);
  if (!repo || !file || !state.changeDiff) return;
  const hunk = state.changeDiff.hunks[index];
  if (!hunk) return;
  const ok = await askConfirm('丢弃代码块', `确定丢弃 ${file.path} 中该代码块的未暂存更改？（会自动创建快照）`, true);
  if (!ok) return;
  const patch = buildHunkPatch(file, hunk);
  try {
    await api.discardHunk(repo.path, patch);
    state.selectedDiffLines.clear();
    toast('已丢弃该代码块更改', 'success');
    await refreshAfterWrite(false);
  } catch (error) {
    report(error);
  }
}

export function toggleLineSelection(hunkIndex: number, rowIndex: number, shiftKey: boolean): void {
  const diff = state.changeDiff;
  if (!diff) return;
  const hunk = diff.hunks[hunkIndex];
  if (!hunk) return;

  if (shiftKey && state.lastLineSelect && state.lastLineSelect.hunk === hunkIndex) {
    const lo = Math.min(state.lastLineSelect.row, rowIndex);
    const hi = Math.max(state.lastLineSelect.row, rowIndex);
    for (let r = lo; r <= hi; r += 1) {
      const row = hunk.rows[r];
      if (row && (row.t === 'add' || row.t === 'del')) {
        state.selectedDiffLines.add(lineSelectKey(hunkIndex, r));
      }
    }
  } else {
    const key = lineSelectKey(hunkIndex, rowIndex);
    if (state.selectedDiffLines.has(key)) state.selectedDiffLines.delete(key);
    else state.selectedDiffLines.add(key);
    state.lastLineSelect = { hunk: hunkIndex, row: rowIndex };
  }

  if (state.fullDiff) renderFullDiffOnly();
  else renderChangesArea();
}

export async function stageSelectedLinesAt(hunkIndex: number): Promise<void> {
  const repo = selectedRepo();
  const file = state.changes.find((item) => changeKey(item) === state.selectedChangeKey);
  if (!repo || !file || !state.changeDiff) return;
  const hunk = state.changeDiff.hunks[hunkIndex];
  if (!hunk) return;
  const isStaged = file.group === 'staged';
  const patch = buildLinesPatch(file, hunk, hunkIndex, state.selectedDiffLines, isStaged ? 'unstage' : 'stage');
  if (!patch) return;
  try {
    await api.stageHunk(repo.path, patch, isStaged);
    state.selectedDiffLines.clear();
    toast(isStaged ? '已撤销暂存选中行' : '已暂存选中行', 'success');
    await refreshAfterWrite(false);
  } catch (error) {
    report(error);
  }
}

export async function discardSelectedLinesAt(hunkIndex: number): Promise<void> {
  const repo = selectedRepo();
  const file = state.changes.find((item) => changeKey(item) === state.selectedChangeKey);
  if (!repo || !file || !state.changeDiff) return;
  const hunk = state.changeDiff.hunks[hunkIndex];
  if (!hunk) return;
  const ok = await askConfirm('丢弃选中行', `确定丢弃 ${file.path} 中选中的代码行？（会自动创建快照）`, true);
  if (!ok) return;
  const patch = buildLinesPatch(file, hunk, hunkIndex, state.selectedDiffLines, 'discard');
  if (!patch) return;
  try {
    await api.discardHunk(repo.path, patch);
    state.selectedDiffLines.clear();
    toast('已丢弃选中的代码行', 'success');
    await refreshAfterWrite(false);
  } catch (error) {
    report(error);
  }
}

export function openDiscardModal(): void {
  const selected = state.changes.find((f) => changeKey(f) === state.selectedChangeKey);
  const unstaged = state.changes.filter((f) => f.group === 'unstaged');
  const targets = selected ? [selected] : unstaged.length ? unstaged : state.changes;
  if (!targets.length) {
    toast('先选中要放弃更改的文件');
    return;
  }
  const repo = selectedRepo();
  if (!repo) return;
  state.modal = { kind: 'discard', data: { repoPath: repo.path, head: repo.head, targets } };
  renderModal();
}

export async function confirmDiscard(): Promise<void> {
  const repo = selectedRepo();
  if (!repo || state.modal?.kind !== 'discard') return;
  const { targets, repoPath, head } = state.modal.data;
  closeModal();
  if (repo.path !== repoPath || repo.head !== head) {
    toast('仓库或 HEAD 已变更，请重新确认', 'error');
    return;
  }
  const { paths, directDeletes, snapshots } = discardPlan(head, targets);
  try {
    await api.discard(repoPath, paths, directDeletes);
    if (selectedRepo()?.path !== repoPath) return;
    toast(discardSummary(snapshots, directDeletes), 'success');
    await loadShelf();
    await refreshAfterWrite(false);
  } catch (error) {
    report(error);
  }
}

const IDENTITY_ERROR_RE = /author identity unknown|please tell me who you are|empty ident name|unable to auto-detect email/i;

export async function saveIdentityAndRetry(): Promise<void> {
  const repo = selectedRepo();
  if (!repo || state.modal?.kind !== 'identity') return;
  const name = (document.getElementById('idNameInput') as HTMLInputElement | null)?.value.trim() ?? '';
  const email = (document.getElementById('idEmailInput') as HTMLInputElement | null)?.value.trim() ?? '';
  const globalScope = Boolean((document.getElementById('idGlobalCheck') as HTMLInputElement | null)?.checked);
  if (!name || !email) {
    toast('请填写用户名和邮箱', 'error');
    return;
  }
  const push = state.modal.data.push;
  state.modal = { kind: 'identity', data: { name, email, push, saving: true } };
  renderModal();
  try {
    await api.setIdentity(repo.path, name, email, globalScope);
    closeModal();
    toast('Git 身份已保存，正在继续提交…', 'success');
    await submitCommit(push);
  } catch (error) {
    state.modal = { kind: 'identity', data: { name, email, push, saving: false } };
    renderModal();
    report(error);
  }
}

export async function submitCommit(push: boolean): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  if (!state.msg.trim()) {
    toast('提交信息不能为空', 'error');
    return;
  }
  const stagedCount = stagedFiles(state.changes).length;
  if (!stagedCount && !state.amend) {
    toast('没有已暂存的文件（请先勾选左侧文件）', 'error');
    return;
  }
  if (state.amend && repo.ahead === 0) {
    const ok = await askConfirm(
      '修改已推送的提交',
      '当前提交看起来已经推送到远端；Amend 后需要 --force-with-lease 才能推送。确定继续？',
      true,
    );
    if (!ok) return;
  }
  state.busy = '提交中…';
  render();
  try {
    const noVerify = state.noVerify && Boolean(state.host?.allowNoVerify);
    const result = await api.commit(repo.path, state.msg, state.amend, push, noVerify);
    clearDraft(repo.id);
    pushMessageHistory(state.msg.trim());
    state.draft = null;
    state.msg = '';
    state.amend = false;
    state.noVerify = false;
    toast(
      result.pushError ? `已提交，但推送失败：${result.pushError}` : `已提交 ${result.hash.slice(0, 7)}`,
      result.pushError ? 'error' : 'success',
    );
    await refreshAfterWrite(true);
  } catch (error) {
    const msg = error instanceof Error ? error.message : String(error);
    if (IDENTITY_ERROR_RE.test(msg)) {
      const existing = await api.getIdentity(repo.path).catch(() => ({ name: '', email: '' }));
      state.modal = { kind: 'identity', data: { name: existing.name, email: existing.email, push, saving: false } };
      renderModal();
      toast('请先配置 Git 用户名和邮箱', 'info');
    } else {
      const detail = error instanceof Error ? error.message : String(error);
      toast(`${detail}（草稿已保留）`, 'error');
    }
  } finally {
    state.busy = null;
    render();
  }
}


// --- three-pane merge (with editable Result) ------------------------------

export async function openMerge(filePath: string): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  try {
    const mergeState = await api.mergeState(repo.path, filePath);
    if (mergeState.binary) {
      state.merge = {
        file: filePath,
        state: mergeState,
        segments: [],
        choices: [],
        active: -1,
        editMode: false,
        customText: null,
        syncScroll: true,
      };
      state.modal = { kind: 'merge' };
      renderModal();
      return;
    }
    const segments = parseMergeLines(mergeState.lines);
    const total = blockCount(segments);
    if (total === 0) {
      toast('该冲突没有可解析的文本块，请用外部工具解决');
      return;
    }
    const choices: MergeChoice[] = segments.map(() => null);
    state.merge = {
      file: filePath,
      state: mergeState,
      segments,
      choices,
      active: total ? 0 : -1,
      editMode: false,
      customText: null,
      syncScroll: true,
    };
    state.modal = { kind: 'merge' };
    renderModal();
  } catch (error) {
    report(error);
  }
}

export function acceptAllMerge(side: 'ours' | 'theirs'): void {
  const merge = state.merge;
  if (!merge) return;
  merge.segments.forEach((segment, index) => {
    if (segment.kind === 'block') merge.choices[index] = side;
  });
  merge.customText = null;
  renderModal();
  toast(side === 'ours' ? '已全部采用左边 Yours' : '已全部采用右边 Theirs', 'success');
}

export async function resolveBinaryMergeSide(side: 'ours' | 'theirs'): Promise<void> {
  const repo = selectedRepo();
  const merge = state.merge;
  if (!repo || !merge) return;
  try {
    await api.mergeResolveSide(repo.path, merge.file, side);
    toast(`已保留 ${side === 'ours' ? 'Yours' : 'Theirs'} 并暂存：${merge.file}`, 'success');
    closeModal();
    await refreshAfterWrite(false);
  } catch (error) {
    report(error);
  }
}


export function toggleMergeEditMode(): void {
  const merge = state.merge;
  if (!merge) return;
  if (!merge.editMode) {
    if (merge.customText === null) {
      merge.customText = resolvedContent(merge.segments, merge.choices, true);
    }
    merge.editMode = true;
    renderModal();
    const editor = document.getElementById('mergeEditor') as HTMLTextAreaElement | null;
    editor?.focus();
  } else {
    merge.editMode = false;
    renderModal();
  }
}

export function resetMergeEditorText(): void {
  const merge = state.merge;
  if (!merge) return;
  merge.customText = resolvedContent(merge.segments, merge.choices, true);
  renderModal();
  const editor = document.getElementById('mergeEditor') as HTMLTextAreaElement | null;
  editor?.focus();
}

export function autoResolveMerge(): void {
  const merge = state.merge;
  if (!merge) return;
  let solved = 0;
  merge.segments.forEach((segment, index) => {
    if (segment.kind !== 'block' || !segment.block || merge.choices[index]) return;
    const choice = autoChoice(segment.block);
    if (choice) {
      merge.choices[index] = choice;
      solved += 1;
    }
  });
  merge.customText = null;
  renderModal();
  toast(solved ? `自动解决了 ${solved} 处简单冲突` : '没有可自动解决的简单冲突');
}

export function acceptMergeBlock(blockIndex: number, choice: MergeChoice): void {
  const merge = state.merge;
  if (!merge) return;
  let seen = 0;
  for (let i = 0; i < merge.segments.length; i += 1) {
    if (merge.segments[i].kind !== 'block') continue;
    if (seen === blockIndex) {
      merge.choices[i] = choice;
      merge.active = blockIndex;
      merge.customText = null;
      break;
    }
    seen += 1;
  }
  renderModal();
}

export function stepMergeBlock(delta: number): void {
  const merge = state.merge;
  if (!merge) return;
  const total = blockCount(merge.segments);
  if (!total) return;
  merge.active = (merge.active + delta + total) % total;
  renderModal();
  document.querySelector(`[data-block-anchor="${merge.active}"]`)?.scrollIntoView({ block: 'center' });
}

export async function applyMerge(): Promise<void> {
  const repo = selectedRepo();
  const merge = state.merge;
  if (!repo || !merge) return;
  let content: string;
  if (merge.editMode) {
    const editor = document.getElementById('mergeEditor') as HTMLTextAreaElement | null;
    content = editor ? editor.value : (merge.customText ?? '');
    if (hasConflictMarkers(content)) {
      toast('编辑结果里仍包含冲突标记（<<<<<<< / ======= / >>>>>>>），请先清理', 'error');
      return;
    }
  } else {
    if (unresolvedCount(merge.segments, merge.choices) > 0) {
      toast('还有未解决的冲突块（或点「编辑结果」手工编辑）', 'error');
      return;
    }
    content = resolvedContent(merge.segments, merge.choices, true);
  }
  try {
    await api.mergeResolve(repo.path, merge.file, content);
    toast(`已解决并暂存：${merge.file}`, 'success');
    closeModal();
    await refreshAfterWrite(false);
  } catch (error) {
    report(error);
  }
}
