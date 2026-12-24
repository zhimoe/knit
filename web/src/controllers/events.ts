// Global DOM event delegation (contextmenu, scroll, input, change, dblclick, click, keydown).

import { api } from '../api';
import type { RebaseAction, Tab } from '../types';
import { clearDraft, saveDraft, saveUi } from '../draft';
import type { BranchModalTab } from '../views/branch';
import { stagedFiles } from '../views/changes';
import { hasConflictMarkers, type MergeChoice } from '../views/merge';
import { renderCommandPalette, renderShelfStatPopover } from '../views/popover';
import { visibleRepos } from '../views/sidebar';
import { basenameOf, icon } from '../views/icons';
import { changeKey, esc, filePaths } from '../views/util';
import { $, type AppState, currentCommit, currentCommitIndex, diffKey, lsSet, selectedRepo, state, visibleCommitList } from '../state';
import { closePopover, showPopover, toast } from '../ui-feedback';
import {
  activeTermTab,
  closeTerminalTab,
  ensureTerminalTab,
  setActiveTerminalTab,
  startTerminalSession,
} from '../terminal-session';
import {
  answerConfirm,
  applySidebarCollapsed,
  askConfirm,
  closeModal,
  refreshLogRowsOnly,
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
  isSameOrUnder,
  loadChangeDiff,
  loadCommitFiles,
  loadLog,
  loadMoreLog,
  loadShelf,
  normKey,
  openCommitDiff,
  openFullDiff,
  refreshAfterWrite,
  rescan,
  resetLogScroll,
  selectRepo,
  stepDiffChange,
  stepDiffFile,
  switchTab,
} from './loader';
import {
  acceptAllMerge,
  acceptMergeBlock,
  applyMerge,
  autoResolveMerge,
  confirmDiscard,
  discardHunkAt,
  discardSelectedLinesAt,
  openMerge,
  resetMergeEditorText,
  resolveBinaryMergeSide,
  saveIdentityAndRetry,
  stageFilesBatch,
  stageHunkAt,
  stageSelectedLinesAt,
  stepMergeBlock,
  submitCommit,
  toggleLineSelection,
  toggleMergeEditMode,
} from './stage-merge';
import {
  addRemoteFromModal,
  checkoutBranchTarget,
  createBranchFromModal,
  createTagFromModal,
  deleteBranchTarget,
  deleteRemoteBranchTarget,
  deleteTagTarget,
  enterCompareMode,
  mergeBranchTarget,
  pushTagTarget,
  rebaseBranchTarget,
  removeRemoteTarget,
  renameBranchTarget,
  runBranchFetch,
  runBranchPull,
  runBranchPush,
  runRepoOpAction,
  saveRemoteUrl,
} from './branch-remote';
import {
  createWorktreeFromForm,
  openReflogModal,
  openSettingsModal,
  openWorktreeInKnit,
  removeWorktreeAndSync,
  resetFromReflog,
  runCloneFromModal,
  runInitFromModal,
  runRebaseStart,
  saveSettingsFromModal,
} from './modals-blame';
import {
  handleDataAct,
  handleNamedAction,
  openChangeFileContextMenu,
  openCommitContextMenu,
  openFilterPopover,
  openRepoContextMenu,
  runCommandAction,
} from './actions';

const quickJumpRows = (): HTMLElement[] =>
  Array.from(document.querySelectorAll<HTMLElement>('#repoList .repo-row[data-repo]'));

const paintRepoCursor = (scroll = false): void => {
  const rows = quickJumpRows();
  if (!rows.length) return;
  const idx = Math.max(0, Math.min(state.repoCursor, rows.length - 1));
  state.repoCursor = idx;
  rows.forEach((row, i) => row.classList.toggle('kbdcursor', i === idx));
  if (scroll) rows[idx]?.scrollIntoView({ block: 'nearest' });
};

const clearRepoCursor = (): void => {
  quickJumpRows().forEach((row) => row.classList.remove('kbdcursor'));
};

const syncSettingsGlobChips = (): void => {
  const input = document.getElementById('setGlobs') as HTMLInputElement | null;
  if (!input) return;
  const active = new Set(
    input.value
      .split(',')
      .map((s) => s.trim())
      .filter(Boolean),
  );
  document.querySelectorAll<HTMLElement>('[data-settings-glob]').forEach((chip) => {
    const glob = chip.dataset.settingsGlob ?? '';
    const on = active.has(glob);
    chip.classList.toggle('primary', on);
    chip.setAttribute('aria-pressed', String(on));
  });
};

export function bindEvents(): void {
  // Unified right-click context menus (commits, changes files, sidebar repos)
  document.addEventListener('contextmenu', (event) => {
    const target = event.target as HTMLElement | null;
    if (!target) return;

    const commitRow = target.closest<HTMLElement>('.commit-row[data-commit]');
    if (commitRow) {
      event.preventDefault();
      const idx = Number(commitRow.dataset.commit ?? -1);
      const commits = visibleCommitList();
      const commit = commits[idx];
      if (!commit) return;
      if (state.commitIndex !== idx) {
        state.commitIndex = idx;
        state.filesHash = '';
        renderLogArea();
        void loadCommitFiles();
      }
      openCommitContextMenu(commit, event.clientX, event.clientY);
      return;
    }

    const changeRow = target.closest<HTMLElement>('.tree-file[data-cfile]');
    if (changeRow) {
      event.preventDefault();
      const key = changeRow.dataset.cfile ?? '';
      const file = state.changes.find((f) => changeKey(f) === key);
      if (file) openChangeFileContextMenu(file, event.clientX, event.clientY);
      return;
    }

    const repoRow = target.closest<HTMLElement>('.repo-row[data-repo]');
    if (repoRow?.dataset.repo) {
      event.preventDefault();
      const repo = state.repos.find((r) => r.path === repoRow.dataset.repo);
      if (repo) openRepoContextMenu(repo, event.clientX, event.clientY);
    }
  });
  // Log scroll virtualization & infinite cursor pagination
  let logScrollRaf = 0;
  let commitSearchTimer = 0;
  const commitList = $('#commitList');
  commitList.addEventListener('scroll', () => {
    state.logScrollTop = commitList.scrollTop;
    if (
      state.logHasMore &&
      !state.logLoading &&
      !state.logLoadingMore &&
      commitList.scrollHeight - commitList.scrollTop - commitList.clientHeight < 240
    ) {
      void loadMoreLog();
    }
    if (visibleCommitList().length > 120 && !logScrollRaf) {
      logScrollRaf = window.requestAnimationFrame(() => {
        logScrollRaf = 0;
        refreshLogRowsOnly();
      });
    }
  });

  // Search inputs & form inputs
  document.addEventListener('input', (event) => {
    const target = event.target as HTMLElement | null;
    if (!target) return;

    if (target.id === 'repoSearch') {
      state.query = (target as HTMLInputElement).value;
      state.repoCursor = 0;
      renderSidebarOnly();
      paintRepoCursor();
      return;
    }
    if (target.id === 'cmdPaletteInput') {
      const q = (target as HTMLInputElement).value.trim().toLowerCase();
      const list = document.getElementById('cmdPaletteList');
      if (list) {
        const items = Array.from(list.querySelectorAll<HTMLButtonElement>('[data-cmd]'));
        let firstVisible: HTMLButtonElement | null = null;
        for (const item of items) {
          const text = (item.textContent ?? '').toLowerCase();
          const show = !q || text.includes(q);
          item.hidden = !show;
          item.classList.remove('active');
          if (show && !firstVisible && !item.disabled) firstVisible = item;
        }
        list.querySelectorAll<HTMLElement>('[data-cmd-group]').forEach((group) => {
          const anyVisible = Array.from(group.querySelectorAll<HTMLButtonElement>('[data-cmd]')).some((b) => !b.hidden);
          group.style.display = anyVisible ? '' : 'none';
        });
        if (firstVisible) firstVisible.classList.add('active');
      }
      return;
    }
    if (target.id === 'setGlobs') {
      syncSettingsGlobChips();
      return;
    }
    if (target.id === 'commitSearch') {
      state.filterQuery = (target as HTMLInputElement).value;
      state.commitIndex = 0;
      state.compare = null;
      state.filesHash = '';
      renderLogArea();
      window.clearTimeout(commitSearchTimer);
      commitSearchTimer = window.setTimeout(() => {
        resetLogScroll();
        void loadLog().then(() => {
          const first = state.commitFiles[0];
          if (first) void openCommitDiff(first);
          else renderDetailsArea();
          render();
        });
      }, 220);
      return;
    }
    if (target.id === 'msgBox') {
      const repo = selectedRepo();
      state.msg = (target as HTMLTextAreaElement).value;
      if (repo) {
        if (state.msg.trim()) {
          saveDraft(repo.id, state.msg);
          state.draft = { text: state.msg, ts: Date.now() };
        } else {
          clearDraft(repo.id);
          state.draft = null;
        }
      }
      const firstLine = state.msg.split('\n')[0] ?? '';
      const charCount = document.getElementById('charCount');
      if (charCount) {
        charCount.textContent = state.msg.trim() ? `首行 ${firstLine.length} / 72` : '';
        charCount.classList.toggle('warn', firstLine.length > 72);
      }
      const canCommit =
        Boolean(state.msg.trim()) && (stagedFiles(state.changes).length > 0 || state.amend) && state.busy !== '提交中…';
      document.querySelectorAll<HTMLButtonElement>('button[data-commit]').forEach((btn) => {
        btn.disabled = !canCommit;
      });
      return;
    }
    if (target.id === 'mergeEditor' && state.merge) {
      state.merge.customText = (target as HTMLTextAreaElement).value;
      const badge = document.getElementById('confCount');
      if (badge) {
        const hasMark = hasConflictMarkers(state.merge.customText);
        badge.className = `mbadge ${hasMark ? 'warn' : 'ok'}`;
        badge.textContent = hasMark ? '包含未清理的冲突标记' : '自由编辑模式 · 可直接应用';
      }
      return;
    }
    if (target.id === 'bmSearch' && state.branchModal) {
      const input = target as HTMLInputElement;
      const pos = input.selectionStart ?? input.value.length;
      state.branchModal.filter = input.value;
      renderModal();
      const next = document.getElementById('bmSearch') as HTMLInputElement | null;
      if (next) {
        next.focus({ preventScroll: true });
        next.setSelectionRange(pos, pos);
      }
      return;
    }
    const rbMsg = target.closest<HTMLInputElement>('[data-rb-msg]');
    if (rbMsg && state.rebase) {
      const idx = Number(rbMsg.dataset.rbMsg ?? -1);
      if (state.rebase.items[idx]) state.rebase.items[idx].message = rbMsg.value;
      return;
    }
    if (target.id === 'imgDiffSlider') {
      const pct = Number((target as HTMLInputElement).value);
      state.imageSlider = Math.max(0, Math.min(100, pct));
      const clip = document.querySelector<HTMLElement>('.img-slider-before-clip');
      const div = document.querySelector<HTMLElement>('.img-slider-divider');
      if (clip) clip.style.clipPath = `inset(0 ${100 - state.imageSlider}% 0 0)`;
      if (div) div.style.left = `${state.imageSlider}%`;
    }
  });

  document.addEventListener('focusout', (event) => {
    if ((event.target as HTMLElement | null)?.id === 'repoSearch') {
      clearRepoCursor();
    }
  });

  document.addEventListener('change', (event) => {
    const target = event.target as HTMLElement | null;
    if (!target) return;

    if (target.id === 'amend') {
      state.amend = (target as HTMLInputElement).checked;
      if (state.amend && !state.msg.trim() && state.commits[0]) {
        state.msg = state.commits[0].subject + (state.commits[0].body ? `\n\n${state.commits[0].body}` : '');
      }
      renderChangesArea();
      return;
    }
    if (target.id === 'noVerify') {
      state.noVerify = (target as HTMLInputElement).checked;
      return;
    }
    const check = target.closest<HTMLInputElement>('[data-check]');
    if (check) {
      const key = check.dataset.check ?? '';
      const file = state.changes.find((f) => changeKey(f) === key);
      if (file) void stageFilesBatch(filePaths(file), check.checked);
      return;
    }
    const rbAct = target.closest<HTMLSelectElement>('[data-rb-action]');
    if (rbAct && state.rebase) {
      const idx = Number(rbAct.dataset.rbAction ?? -1);
      if (state.rebase.items[idx]) {
        state.rebase.items[idx].action = rbAct.value as RebaseAction;
        renderModal();
      }
    }
  });

  // Double-click file row opens full-page diff
  document.addEventListener('dblclick', (event) => {
    const target = event.target as HTMLElement | null;
    if (!target) return;
    const commitRow = target.closest<HTMLElement>('.file-row[data-file-index]');
    if (commitRow) {
      const idx = Number(commitRow.dataset.fileIndex ?? -1);
      const file = state.commitFiles[idx];
      if (file) {
        void openCommitDiff(file).then(() => openFullDiff('commit'));
      }
      return;
    }
    const treeFile = target.closest<HTMLElement>('.tree-file[data-cfile]');
    if (treeFile && !target.closest('input,label,button')) {
      const key = treeFile.dataset.cfile ?? '';
      const file = state.changes.find((f) => changeKey(f) === key);
      if (file) {
        state.selectedChangeKey = key;
        void loadChangeDiff(file).then(() => openFullDiff('worktree'));
      }
    }
  });

  // Main click delegation
  document.addEventListener('click', (event) => {
    const target = event.target as HTMLElement | null;
    if (!target) return;
    document.querySelectorAll<HTMLDetailsElement>('details.row-more[open]').forEach((menu) => {
      if (!menu.contains(target)) menu.removeAttribute('open');
    });

    // Close popover if click outside popover & trigger
    if (state.popover && !target.closest('.popover') && !target.closest('[data-popover-trigger]')) {
      closePopover();
    }

    // Modal backdrop / close buttons
    if (target.dataset.modalBackdrop === '1' || target.closest('[data-modal-close]')) {
      closeModal();
      return;
    }
    if (target.closest('#confirmCancel')) {
      answerConfirm(false);
      return;
    }
    if (target.closest('#confirmOk')) {
      answerConfirm(true);
      return;
    }
    if (target.closest('#confirmDiscardBtn')) {
      void confirmDiscard();
      return;
    }

    // Settings modal workspace controls (staged in the DOM until Save)
    const globBtn = target.closest<HTMLElement>('[data-settings-glob]');
    if (globBtn) {
      const input = document.getElementById('setGlobs') as HTMLInputElement | null;
      if (!input) return;
      const glob = globBtn.dataset.settingsGlob ?? '';
      const list = input.value
        .split(',')
        .map((s) => s.trim())
        .filter(Boolean);
      const at = list.indexOf(glob);
      if (at >= 0) list.splice(at, 1);
      else list.push(glob);
      input.value = list.join(', ');
      syncSettingsGlobChips();
      return;
    }
    if (target.closest('#setAddExtraRoot')) {
      void (async () => {
        let picked = '';
        try {
          picked = await api.pickExtraRoot();
        } catch (error) {
          report(error);
          return;
        }
        if (!picked) return;
        const list = document.getElementById('setExtraRootsList');
        if (!list) return;
        const rootInput = (document.getElementById('setRoot') as HTMLInputElement | null)?.value.trim() ?? '';
        const key = normKey(picked);
        if (rootInput && normKey(rootInput) === key) {
          toast('该目录已是工作区根目录');
          return;
        }
        const existing = Array.from(list.querySelectorAll<HTMLElement>('[data-extra-root-path]')).map(
          (el) => el.dataset.extraRootPath ?? '',
        );
        if (existing.some((item) => normKey(item) === key)) {
          toast('该目录已添加');
          return;
        }
        document.querySelectorAll<HTMLElement>('#setExcludedList [data-excluded-repo-path]').forEach((el) => {
          if (isSameOrUnder(el.dataset.excludedRepoPath ?? '', picked)) el.remove();
        });
        list.insertAdjacentHTML(
          'beforeend',
          `<span class="exclude-chip" data-extra-root-path="${esc(picked)}" title="${esc(picked)}">${esc(
            basenameOf(picked),
          )}<button type="button" data-settings-extra-remove="${esc(picked)}" title="移除 ${esc(picked)}">${icon(
            'x',
          )}</button></span>`,
        );
        const counts = document.getElementById('setExtraRootCount');
        if (counts) counts.textContent = String(list.querySelectorAll('[data-extra-root-path]').length);
        const exCounts = document.getElementById('setExcludedCount');
        const exList = document.getElementById('setExcludedList');
        if (exCounts && exList) exCounts.textContent = String(exList.querySelectorAll('[data-excluded-repo-path]').length);
      })();
      return;
    }
    const settingsExtraRemove = target.closest<HTMLElement>('[data-settings-extra-remove]');
    if (settingsExtraRemove?.dataset.settingsExtraRemove) {
      const chip = settingsExtraRemove.closest<HTMLElement>('[data-extra-root-path]');
      chip?.remove();
      const list = document.getElementById('setExtraRootsList');
      const counts = document.getElementById('setExtraRootCount');
      if (counts && list) counts.textContent = String(list.querySelectorAll('[data-extra-root-path]').length);
      return;
    }
    const settingsExcludedRestore = target.closest<HTMLElement>('[data-settings-excluded-restore]');
    if (settingsExcludedRestore?.dataset.settingsExcludedRestore) {
      settingsExcludedRestore.closest<HTMLElement>('[data-excluded-repo-path]')?.remove();
      const exCounts = document.getElementById('setExcludedCount');
      const exList = document.getElementById('setExcludedList');
      if (exCounts && exList) exCounts.textContent = String(exList.querySelectorAll('[data-excluded-repo-path]').length);
      return;
    }
    const moreFilterBtn = target.closest<HTMLElement>('[data-more-filter]');
    if (moreFilterBtn?.dataset.moreFilter) {
      const anchor =
        document.querySelector<HTMLElement>('[data-pop="morefilters"]') ?? (moreFilterBtn as HTMLElement);
      openFilterPopover(moreFilterBtn.dataset.moreFilter, anchor);
      return;
    }
    const sideMenu = target.closest<HTMLElement>('[data-sidemenu]');
    if (sideMenu?.dataset.sidemenu) {
      const item = sideMenu.dataset.sidemenu;
      closePopover();
      if (item === 'rescan') void rescan();
      else if (item === 'add-root') void addExtraRoot();
      else if (item === 'root-settings') openSettingsModal(true);
      return;
    }

    // Merge modal
    if (target.closest('#mergeClose')) {
      closeModal();
      return;
    }
    if (target.closest('#mergeApply')) {
      void applyMerge();
      return;
    }
    if (target.closest('#autoResolve')) {
      autoResolveMerge();
      return;
    }
    if (target.closest('#mergeAllOurs')) {
      acceptAllMerge('ours');
      return;
    }
    if (target.closest('#mergeAllTheirs')) {
      acceptAllMerge('theirs');
      return;
    }
    if (target.closest('#mergeSyncScroll') && state.merge) {
      state.merge.syncScroll = !state.merge.syncScroll;
      renderModal();
      return;
    }
    const mergeSideBtn = target.closest<HTMLElement>('[data-merge-side]');
    if (mergeSideBtn?.dataset.mergeSide) {
      void resolveBinaryMergeSide(mergeSideBtn.dataset.mergeSide as 'ours' | 'theirs');
      return;
    }
    if (target.closest('#mergeToggleEdit')) {
      toggleMergeEditMode();
      return;
    }
    if (target.closest('#mergeResetText')) {
      resetMergeEditorText();
      return;
    }
    const mergeNav = target.closest<HTMLElement>('[data-merge-nav]');
    if (mergeNav) {
      stepMergeBlock(Number(mergeNav.dataset.mergeNav ?? 0));
      return;
    }
    const acceptBtn = target.closest<HTMLElement>('[data-accept]');
    if (acceptBtn) {
      acceptMergeBlock(Number(acceptBtn.dataset.block ?? 0), acceptBtn.dataset.accept as MergeChoice);
      return;
    }

    // Branch / Tags / Remotes modal
    const bmTab = target.closest<HTMLElement>('[data-bm-tab]');
    if (bmTab?.dataset.bmTab && state.branchModal) {
      state.branchModal.tab = bmTab.dataset.bmTab as BranchModalTab;
      state.branchModal.editingRemote = null;
      state.branchModal.showCreate = false;
      renderModal();
      return;
    }
    if (target.closest('#bmToggleCreate') && state.branchModal) {
      state.branchModal.showCreate = !state.branchModal.showCreate;
      renderModal();
      if (state.branchModal.showCreate) {
        (document.getElementById('bmNewName') as HTMLInputElement | null)?.focus();
      }
      return;
    }
    const bmOp = target.closest<HTMLElement>('[data-bm-op]');
    if (bmOp) {
      const op = bmOp.dataset.bmOp;
      if (op === 'fetch') void runBranchFetch();
      else if (op === 'pull') void runBranchPull(false);
      else if (op === 'pull-rebase') void runBranchPull(true);
      else if (op === 'push') void runBranchPush(false);
      return;
    }
    if (target.closest('#bmCreateBtn')) {
      void createBranchFromModal();
      return;
    }
    if (target.closest('#tagCreateBtn')) {
      void createTagFromModal();
      return;
    }
    const tagPush = target.closest<HTMLElement>('[data-tag-push]');
    if (tagPush?.dataset.tagPush) {
      void pushTagTarget(tagPush.dataset.tagPush);
      return;
    }
    const tagDel = target.closest<HTMLElement>('[data-tag-delete]');
    if (tagDel?.dataset.tagDelete) {
      void deleteTagTarget(tagDel.dataset.tagDelete);
      return;
    }
    if (target.closest('#rmAddBtn')) {
      void addRemoteFromModal();
      return;
    }
    const rmEdit = target.closest<HTMLElement>('[data-rm-edit]');
    if (rmEdit?.dataset.rmEdit && state.branchModal) {
      state.branchModal.editingRemote = rmEdit.dataset.rmEdit;
      renderModal();
      return;
    }
    if (target.closest('[data-rm-cancel]') && state.branchModal) {
      state.branchModal.editingRemote = null;
      renderModal();
      return;
    }
    const rmSave = target.closest<HTMLElement>('[data-rm-save]');
    if (rmSave?.dataset.rmSave) {
      void saveRemoteUrl(rmSave.dataset.rmSave);
      return;
    }
    const rmRemove = target.closest<HTMLElement>('[data-rm-remove]');
    if (rmRemove?.dataset.rmRemove) {
      void removeRemoteTarget(rmRemove.dataset.rmRemove);
      return;
    }

    // Settings modal
    if (target.closest('#saveSettingsBtn')) {
      void saveSettingsFromModal();
      return;
    }

    // Reflog modal
    const rfSelect = target.closest<HTMLElement>('[data-rf-select]');
    if (rfSelect && state.reflog) {
      const idx = Number(rfSelect.dataset.rfSelect ?? 0);
      if (idx >= 0 && idx < state.reflog.entries.length) {
        state.reflog.selected = idx;
        renderModal();
      }
      return;
    }
    if (target.closest('#rfRefreshBtn')) {
      void openReflogModal();
      return;
    }
    const rfReset = target.closest<HTMLElement>('[data-rf-reset]');
    if (rfReset?.dataset.rfReset && rfReset.dataset.rfMode) {
      void resetFromReflog(rfReset.dataset.rfReset, rfReset.dataset.rfMode as 'soft' | 'mixed' | 'hard');
      return;
    }

    // Clone / Init repo modal
    const repoModalTab = target.closest<HTMLElement>('[data-repomodal-tab]');
    if (repoModalTab?.dataset.repomodalTab && state.repoModal) {
      state.repoModal.tab = repoModalTab.dataset.repomodalTab as 'clone' | 'init';
      renderModal();
      return;
    }
    if (target.closest('#doCloneBtn')) {
      void runCloneFromModal();
      return;
    }
    if (target.closest('#doInitBtn')) {
      void runInitFromModal();
      return;
    }

    // Pickaxe popover buttons
    if (target.closest('#pickaxeApplyBtn')) {
      const input = document.getElementById('pickaxeInput') as HTMLInputElement | null;
      const reBox = document.getElementById('pickaxeRegex') as HTMLInputElement | null;
      state.pickaxeQuery = input?.value.trim() ?? '';
      state.pickaxeRegex = Boolean(reBox?.checked);
      state.commitIndex = 0;
      closePopover();
      resetLogScroll();
      void loadLog().then(() => {
        const first = state.commitFiles[0];
        if (first) void openCommitDiff(first);
        render();
      });
      return;
    }
    if (target.closest('#pickaxeClearBtn')) {
      state.pickaxeQuery = '';
      state.pickaxeRegex = false;
      state.commitIndex = 0;
      closePopover();
      resetLogScroll();
      void loadLog().then(() => {
        const first = state.commitFiles[0];
        if (first) void openCommitDiff(first);
        render();
      });
      return;
    }
    if (target.closest('#saveIdentityBtn')) {
      void saveIdentityAndRetry();
      return;
    }
    const opActionBtn = target.closest<HTMLElement>('[data-opaction]');
    if (opActionBtn?.dataset.opaction) {
      const [op, action] = opActionBtn.dataset.opaction.split(':') as [
        'merge' | 'cherry-pick' | 'revert',
        'continue' | 'abort' | 'skip',
      ];
      if (op && action) void runRepoOpAction(op, action);
      return;
    }
    const bmCo = target.closest<HTMLElement>('[data-bm-checkout]');
    if (bmCo?.dataset.bmCheckout) {
      void checkoutBranchTarget(bmCo.dataset.bmCheckout);
      return;
    }
    const bmMerge = target.closest<HTMLElement>('[data-bm-merge]');
    if (bmMerge?.dataset.bmMerge) {
      void mergeBranchTarget(bmMerge.dataset.bmMerge);
      return;
    }
    const bmRebase = target.closest<HTMLElement>('[data-bm-rebase]');
    if (bmRebase?.dataset.bmRebase) {
      void rebaseBranchTarget(bmRebase.dataset.bmRebase);
      return;
    }
    const bmRename = target.closest<HTMLElement>('[data-bm-rename]');
    if (bmRename?.dataset.bmRename && state.branchModal) {
      state.branchModal.editingBranch = bmRename.dataset.bmRename;
      renderModal();
      window.setTimeout(() => (document.getElementById('bmRenameInput') as HTMLInputElement | null)?.focus(), 0);
      return;
    }
    const bmRenameSave = target.closest<HTMLElement>('[data-bm-rename-save]');
    if (bmRenameSave?.dataset.bmRenameSave) {
      void renameBranchTarget(bmRenameSave.dataset.bmRenameSave);
      return;
    }
    if (target.closest('[data-bm-rename-cancel]') && state.branchModal) {
      state.branchModal.editingBranch = null;
      renderModal();
      return;
    }
    const bmDel = target.closest<HTMLElement>('[data-bm-delete]');
    if (bmDel?.dataset.bmDelete) {
      void deleteBranchTarget(bmDel.dataset.bmDelete);
      return;
    }
    const bmDelRemote = target.closest<HTMLElement>('[data-bm-delete-remote]');
    if (bmDelRemote?.dataset.bmDeleteRemote) {
      void deleteRemoteBranchTarget(bmDelRemote.dataset.bmDeleteRemote);
      return;
    }

    // Rebase modal
    if (target.closest('#rebaseClose')) {
      closeModal();
      return;
    }
    if (target.closest('#rebaseStart')) {
      void runRebaseStart();
      return;
    }
    const rbMove = target.closest<HTMLElement>('[data-rb-move]');
    if (rbMove && state.rebase) {
      const [idxStr, deltaStr] = (rbMove.dataset.rbMove ?? '').split(':');
      const idx = Number(idxStr);
      const next = idx + Number(deltaStr);
      if (next >= 0 && next < state.rebase.items.length) {
        const [item] = state.rebase.items.splice(idx, 1);
        if (item) state.rebase.items.splice(next, 0, item);
        renderModal();
      }
      return;
    }

    // Worktree modal
    if (target.closest('#wtClose')) {
      closeModal();
      return;
    }
    if (target.closest('#wtCreate')) {
      void createWorktreeFromForm();
      return;
    }
    if (target.closest('#wtPrune')) {
      const repo = selectedRepo();
      if (repo) {
        void api
          .worktreePrune(repo.path)
          .then(async () => {
            toast('已清理失效 worktree 引用', 'success');
            const list = await api.worktreeList(repo.path);
            if (state.worktree) state.worktree = { items: list.worktrees, busy: false };
            renderModal();
          })
          .catch(report);
      }
      return;
    }
    const wtView = target.closest<HTMLElement>('[data-wt-view]');
    if (wtView?.dataset.wtView) {
      void openWorktreeInKnit(wtView.dataset.wtView);
      return;
    }
    const wtOpen = target.closest<HTMLElement>('[data-wt-open]');
    if (wtOpen?.dataset.wtOpen) {
      void api.openFile(wtOpen.dataset.wtOpen, 0).catch(report);
      return;
    }
    const wtRemove = target.closest<HTMLElement>('[data-wt-remove]');
    if (wtRemove?.dataset.wtRemove) {
      void removeWorktreeAndSync(wtRemove.dataset.wtRemove);
      return;
    }

    // Popover items
    const branchAllBtn = target.closest<HTMLElement>('[data-branchall]');
    if (branchAllBtn) {
      state.branchAll = branchAllBtn.dataset.branchall === '1';
      closePopover();
      state.commitIndex = 0;
      resetLogScroll();
      void loadLog().then(() => {
        const first = state.commitFiles[0];
        if (first) void openCommitDiff(first);
        render();
      });
      return;
    }
    const authorBtn = target.closest<HTMLElement>('[data-author]');
    if (authorBtn) {
      state.authorFilter = authorBtn.dataset.author ?? '';
      state.commitIndex = 0;
      state.compare = null;
      state.filesHash = '';
      closePopover();
      resetLogScroll();
      void loadLog().then(() => {
        const first = state.commitFiles[0];
        if (first) void openCommitDiff(first);
        else renderDetailsArea();
        render();
      });
      return;
    }
    const timeBtn = target.closest<HTMLElement>('[data-time]');
    if (timeBtn) {
      state.timeFilter = (timeBtn.dataset.time as AppState['timeFilter']) ?? 'all';
      state.commitIndex = 0;
      state.compare = null;
      state.filesHash = '';
      closePopover();
      resetLogScroll();
      void loadLog().then(() => {
        const first = state.commitFiles[0];
        if (first) void openCommitDiff(first);
        else renderDetailsArea();
        render();
      });
      return;
    }
    const fpBtn = target.closest<HTMLElement>('[data-filterpath]');
    if (fpBtn) {
      state.fileFilter = fpBtn.dataset.filterpath || null;
      state.commitIndex = 0;
      closePopover();
      resetLogScroll();
      void loadLog().then(() => {
        const first = state.commitFiles[0];
        if (first) void openCommitDiff(first);
        render();
      });
      return;
    }
    const useMsg = target.closest<HTMLElement>('[data-usemsg]');
    if (useMsg) {
      const repo = selectedRepo();
      state.msg = useMsg.dataset.usemsg ?? '';
      if (repo) {
        saveDraft(repo.id, state.msg);
        state.draft = { text: state.msg, ts: Date.now() };
      }
      closePopover();
      renderChangesArea();
      return;
    }
    const cmdBtn = target.closest<HTMLElement>('[data-cmd]');
    if (cmdBtn?.dataset.cmd) {
      const cmd = cmdBtn.dataset.cmd;
      closePopover();
      void runCommandAction(cmd);
      return;
    }

    // Popover triggers
    const popBtn = target.closest<HTMLElement>('[data-pop]');
    if (popBtn?.dataset.pop) {
      openFilterPopover(popBtn.dataset.pop, popBtn);
      return;
    }

    // Sidebar actions
    const excludeBtn = target.closest<HTMLElement>('[data-exclude]');
    if (excludeBtn?.dataset.exclude) {
      event.stopPropagation();
      const p = excludeBtn.dataset.exclude;
      if (!state.excluded.includes(p)) state.excluded.push(p);
      if (state.host) void api.setExclusions(state.host.excludeGlobs, state.excluded).catch(report);
      if (state.selectedPath === p) {
        const next = visibleRepos(state.repos, state.excluded, state.query)[0];
        if (next) void selectRepo(next.path);
        else {
          state.selectedPath = '';
          render();
        }
      } else {
        renderSidebarOnly();
      }
      return;
    }
    const restoreBtn = target.closest<HTMLElement>('[data-restore]');
    if (restoreBtn?.dataset.restore) {
      event.stopPropagation();
      const p = restoreBtn.dataset.restore;
      state.excluded = state.excluded.filter((x) => x !== p);
      if (state.host) void api.setExclusions(state.host.excludeGlobs, state.excluded).catch(report);
      renderSidebarOnly();
      return;
    }
    const repoMenuBtn = target.closest<HTMLElement>('[data-repo-menu]');
    if (repoMenuBtn?.dataset.repoMenu) {
      event.stopPropagation();
      const repo = state.repos.find((r) => r.path === repoMenuBtn.dataset.repoMenu);
      if (repo) {
        const rect = repoMenuBtn.getBoundingClientRect();
        openRepoContextMenu(repo, Math.round(rect.right), Math.round(rect.bottom + 4));
      }
      return;
    }
    const repoFilterBtn = target.closest<HTMLElement>('[data-repofilter]');
    if (repoFilterBtn?.dataset.repofilter) {
      const next = repoFilterBtn.dataset.repofilter as 'all' | 'dirty' | 'sync' | 'conflict';
      state.repoFilter = next;
      renderSidebarOnly();
      return;
    }
    if (target.closest('[data-toggle-excluded]')) {
      state.excludedOpen = !state.excludedOpen;
      renderSidebarOnly();
      return;
    }
    const repoRow = target.closest<HTMLElement>('[data-repo]');
    if (repoRow?.dataset.repo) {
      void selectRepo(repoRow.dataset.repo);
      return;
    }

    // View tabs
    const viewTab = target.closest<HTMLElement>('[data-view]');
    if (viewTab?.dataset.view) {
      void switchTab(viewTab.dataset.view as Tab);
      return;
    }

    // Commit row selection (supports ⌘/Ctrl multi-select & Shift range select)
    const commitRow = target.closest<HTMLElement>('.commit-row[data-commit]');
    if (commitRow) {
      const idx = Number(commitRow.dataset.commit ?? 0);
      const commits = visibleCommitList();
      const clicked = commits[idx];
      if (!clicked) return;

      if (event.metaKey || event.ctrlKey) {
        if (!state.selectedHashes.size) {
          const cur = commits[currentCommitIndex()];
          if (cur) state.selectedHashes.add(cur.hash);
        }
        if (state.selectedHashes.has(clicked.hash)) {
          if (state.selectedHashes.size > 1) state.selectedHashes.delete(clicked.hash);
        } else {
          state.selectedHashes.add(clicked.hash);
        }
        state.commitIndex = idx;
        renderLogArea();
        if (state.selectedHashes.size === 2) {
          const pair = commits.filter((c) => state.selectedHashes.has(c.hash));
          if (pair.length === 2) void enterCompareMode(pair[0], pair[1]);
        } else {
          state.compare = null;
          renderDetailsArea();
        }
        return;
      }

      if (event.shiftKey) {
        const from = currentCommitIndex();
        const lo = Math.min(from, idx);
        const hi = Math.max(from, idx);
        state.selectedHashes.clear();
        for (let i = lo; i <= hi; i += 1) {
          if (commits[i]) state.selectedHashes.add(commits[i].hash);
        }
        state.commitIndex = idx;
        renderLogArea();
        if (state.selectedHashes.size === 2) {
          const pair = commits.filter((c) => state.selectedHashes.has(c.hash));
          if (pair.length === 2) void enterCompareMode(pair[0], pair[1]);
        } else {
          state.compare = null;
          renderDetailsArea();
        }
        return;
      }

      state.selectedHashes.clear();
      state.compare = null;
      state.commitIndex = idx;
      state.filesHash = '';
      state.selectedFile = null;
      state.diff = null;
      state.imagePreview = null;
      state.blame = null;
      renderLogArea();
      void loadCommitFiles().then(() => {
        const first = state.commitFiles[0];
        if (first) void openCommitDiff(first);
      });
      return;
    }

    // Details folder toggle & file selection
    const detailFolder = target.closest<HTMLElement>('[data-detail-folder]');
    if (detailFolder?.dataset.detailFolder) {
      const p = detailFolder.dataset.detailFolder;
      if (state.detailCollapsed.has(p)) state.detailCollapsed.delete(p);
      else state.detailCollapsed.add(p);
      renderDetailsArea();
      return;
    }
    const fileHistoryBtn = target.closest<HTMLElement>('[data-act="hist"][data-file]');
    if (fileHistoryBtn) {
      event.stopPropagation();
      const file = state.commitFiles[Number(fileHistoryBtn.dataset.file ?? -1)];
      if (file) {
        state.fileFilter = file.path;
        state.commitIndex = 0;
        resetLogScroll();
        void loadLog().then(() => {
          const first = state.commitFiles[0];
          if (first) void openCommitDiff(first);
          render();
        });
      }
      return;
    }
    const fileRow = target.closest<HTMLElement>('.file-row[data-file-index]');
    if (fileRow) {
      const file = state.commitFiles[Number(fileRow.dataset.fileIndex ?? -1)];
      if (file) void openCommitDiff(file);
      return;
    }

    // Changes tree folder toggle, merge button, file selection
    const treeFolder = target.closest<HTMLElement>('[data-tree-folder]');
    if (treeFolder?.dataset.treeFolder) {
      const p = treeFolder.dataset.treeFolder;
      if (state.worktreeCollapsed.has(p)) state.worktreeCollapsed.delete(p);
      else state.worktreeCollapsed.add(p);
      renderChangesArea();
      return;
    }
    const mergeBtn = target.closest<HTMLElement>('[data-merge]');
    if (mergeBtn?.dataset.merge) {
      event.stopPropagation();
      void openMerge(mergeBtn.dataset.merge);
      return;
    }
    const cfileRow = target.closest<HTMLElement>('[data-cfile]');
    if (cfileRow && !target.closest('input,label,button')) {
      const key = cfileRow.dataset.cfile ?? '';
      const file = state.changes.find((f) => changeKey(f) === key);
      if (file) {
        state.selectedChangeKey = key;
        void loadChangeDiff(file);
      }
      return;
    }

    // Diff toolbar / fold / hunk actions
    const diffModeBtn = target.closest<HTMLElement>('[data-diffmode]');
    if (diffModeBtn?.dataset.diffmode) {
      state.diffMode = diffModeBtn.dataset.diffmode as 'split' | 'unified';
      const repo = selectedRepo();
      if (repo) saveUi(repo.id, { diffMode: state.diffMode, ignoreWhitespace: state.ignoreWhitespace });
      if (state.fullDiff) renderFullDiffOnly();
      else if (state.tab === 'changes') renderChangesArea();
      else renderDetailsArea();
      return;
    }
    const hunkBtn = target.closest<HTMLElement>('[data-stage-hunk]');
    if (hunkBtn) {
      void stageHunkAt(Number(hunkBtn.dataset.stageHunk ?? 0));
      return;
    }
    const discardHunkBtn = target.closest<HTMLElement>('[data-discard-hunk]');
    if (discardHunkBtn) {
      void discardHunkAt(Number(discardHunkBtn.dataset.discardHunk ?? 0));
      return;
    }
    const stageLinesBtn = target.closest<HTMLElement>('[data-stage-lines]');
    if (stageLinesBtn) {
      void stageSelectedLinesAt(Number(stageLinesBtn.dataset.stageLines ?? 0));
      return;
    }
    const discardLinesBtn = target.closest<HTMLElement>('[data-discard-lines]');
    if (discardLinesBtn) {
      void discardSelectedLinesAt(Number(discardLinesBtn.dataset.discardLines ?? 0));
      return;
    }
    const lineSelEl = target.closest<HTMLElement>('[data-line-select]');
    if (lineSelEl?.dataset.lineSelect) {
      const [hStr, rStr] = lineSelEl.dataset.lineSelect.split(':');
      toggleLineSelection(Number(hStr), Number(rStr), event.shiftKey);
      return;
    }
    const imgModeBtn = target.closest<HTMLElement>('[data-img-mode]');
    if (imgModeBtn?.dataset.imgMode) {
      state.imageMode = imgModeBtn.dataset.imgMode as 'side' | 'slider';
      if (state.fullDiff) renderFullDiffOnly();
      else if (state.tab === 'changes') renderChangesArea();
      else renderDetailsArea();
      return;
    }
    if (target.closest('[data-fold]')) {
      const isWorktree = state.fullDiff ? state.fullDiffSource === 'worktree' : state.tab === 'changes';
      const file = isWorktree
        ? state.changes.find((f) => changeKey(f) === state.selectedChangeKey) ?? null
        : state.selectedFile;
      if (file) {
        state.expanded[diffKey(isWorktree ? 'workdir' : 'commit', changeKey(file))] = true;
        if (isWorktree) void loadChangeDiff(file);
        else void openCommitDiff(file);
      }
      return;
    }
    if (target.closest('[data-render-all]')) {
      const isWorktree = state.fullDiff ? state.fullDiffSource === 'worktree' : state.tab === 'changes';
      const file = isWorktree
        ? state.changes.find((f) => changeKey(f) === state.selectedChangeKey) ?? null
        : state.selectedFile;
      if (file) {
        state.renderAll[diffKey(isWorktree ? 'workdir' : 'commit', changeKey(file))] = true;
        if (state.fullDiff) renderFullDiffOnly();
        else if (isWorktree) renderChangesArea();
        else renderDetailsArea();
      }
      return;
    }

    // Blame gutter click -> jump to commit
    const blameCommit = target.closest<HTMLElement>('[data-blame-commit]');
    if (blameCommit?.dataset.blameCommit) {
      const hash = blameCommit.dataset.blameCommit;
      const idx = visibleCommitList().findIndex((c) => c.hash === hash || c.hash.startsWith(hash));
      if (idx >= 0) {
        state.blame = null;
        state.fullDiff = false;
        state.tab = 'log';
        state.commitIndex = idx;
        state.filesHash = '';
        void loadCommitFiles().then(() => {
          const first = state.commitFiles[0];
          if (first) void openCommitDiff(first);
          render();
        });
      } else {
        toast(`提交 ${hash.slice(0, 7)} 不在当前已加载列表内`);
      }
      return;
    }

    // Commit buttons & draft clear
    const commitBtn = target.closest<HTMLElement>('button[data-commit]');
    if (commitBtn) {
      void submitCommit(commitBtn.dataset.commit === 'push');
      return;
    }
    if (target.closest('[data-cleardraft]')) {
      const repo = selectedRepo();
      if (repo) clearDraft(repo.id);
      state.draft = null;
      state.msg = '';
      renderChangesArea();
      return;
    }

    // Shelf row actions
    const shelfStat = target.closest<HTMLElement>('[data-shelfstat]');
    if (shelfStat?.dataset.shelfstat) {
      const repo = selectedRepo();
      if (repo) {
        void api
          .shelfStat(repo.path, shelfStat.dataset.shelfstat)
          .then((res) => showPopover(shelfStat, 'pop-shelfstat', renderShelfStatPopover(res.text), 380, 'right'))
          .catch(report);
      }
      return;
    }
    const shelfApply = target.closest<HTMLElement>('[data-shelfapply]');
    if (shelfApply?.dataset.shelfapply) {
      const repo = selectedRepo();
      if (repo) {
        void api
          .shelfApply(repo.path, shelfApply.dataset.shelfapply, false)
          .then(async () => {
            toast('已应用到工作区', 'success');
            await refreshAfterWrite(false);
            await switchTab('changes');
          })
          .catch(report);
      }
      return;
    }
    const shelfPop = target.closest<HTMLElement>('[data-shelfpop]');
    if (shelfPop?.dataset.shelfpop) {
      const repo = selectedRepo();
      if (repo) {
        void api
          .shelfApply(repo.path, shelfPop.dataset.shelfpop, true)
          .then(async () => {
            toast('已 Pop Stash 到工作区', 'success');
            await loadShelf();
            await refreshAfterWrite(false);
            await switchTab('changes');
          })
          .catch(report);
      }
      return;
    }
    const shelfDrop = target.closest<HTMLElement>('[data-shelfdrop]');
    if (shelfDrop?.dataset.shelfdrop) {
      const repo = selectedRepo();
      const id = shelfDrop.dataset.shelfdrop;
      if (repo) {
        void askConfirm('删除 Shelf 项', `确定删除 ${id}？`, true).then(async (ok) => {
          if (!ok) return;
          await api.shelfDrop(repo.path, id).catch(report);
          await loadShelf();
          renderAuxArea();
        });
      }
      return;
    }

    // Terminal tabs
    const termTabBtn = target.closest<HTMLElement>('[data-term-tab]');
    if (termTabBtn?.dataset.termTab) {
      setActiveTerminalTab(termTabBtn.dataset.termTab);
      renderTerminalOnly(true);
      startTerminalSession(termTabBtn.dataset.termTab);
      return;
    }
    const termCloseBtn = target.closest<HTMLElement>('[data-term-close]');
    if (termCloseBtn?.dataset.termClose) {
      const tabId = termCloseBtn.dataset.termClose;
      // The tab is detached synchronously. Don't wait for the PTY to stop.
      void closeTerminalTab(tabId);
      renderTerminalOnly(state.termOpen);
      const active = activeTermTab();
      if (state.termOpen && active) startTerminalSession(active.id);
      return;
    }

    // Named `data-action` handlers
    const actionEl = target.closest<HTMLElement>('[data-action]');
    if (actionEl?.dataset.action) {
      void handleNamedAction(actionEl.dataset.action, actionEl);
      return;
    }

    // Legacy / shared `data-act` handlers
    const actEl = target.closest<HTMLElement>('[data-act]');
    if (actEl?.dataset.act) {
      void handleDataAct(actEl.dataset.act);
    }
  });

  // Ctrl+J must toggle before xterm's hidden textarea consumes the key.
  document.addEventListener('keydown', (event) => {
    if (!(event.metaKey || event.ctrlKey) || event.key.toLowerCase() !== 'j') return;
    const target = event.target as HTMLElement | null;
    const editable = Boolean(target && (target.tagName === 'INPUT' || target.tagName === 'TEXTAREA' || target.isContentEditable));
    if (editable && !target?.closest('.term-xterm')) return;
    event.preventDefault();
    event.stopPropagation();
    state.termOpen = !state.termOpen;
    const tab = state.termOpen ? ensureTerminalTab() : null;
    renderTerminalOnly(state.termOpen);
    if (tab) startTerminalSession(tab.id);
  }, true);

  // Keyboard shortcuts
  document.addEventListener('keydown', (event) => {
    const meta = event.metaKey || event.ctrlKey;
    const target = event.target as HTMLElement | null;
    const inInput = Boolean(target && (target.tagName === 'INPUT' || target.tagName === 'TEXTAREA' || target.tagName === 'SELECT'));
    const inTerminal = Boolean(target?.closest('.term-xterm'));

    if (event.key === 'Escape') {
      if (state.modal) {
        closeModal();
        return;
      }
      if (state.popover) {
        closePopover();
        return;
      }
      if (state.fullDiff) {
        closeFullDiff();
        return;
      }
      if (state.blame) {
        state.blame = null;
        render();
        return;
      }
    }

    // xterm owns the keyboard while focused (readline/TUI); only the Ctrl+J
    // capture handler above is allowed to intercept.
    if (inTerminal) return;

    // Alt+↓ / Alt+↑ jumps between changed blocks without touching commit or
    // file navigation.
    if (event.altKey && !inInput && !state.modal && (event.key === 'ArrowDown' || event.key === 'ArrowUp')) {
      event.preventDefault();
      stepDiffChange(event.key === 'ArrowDown' ? 1 : -1);
      return;
    }

    // ⌘P quick jump: type to filter, ↑/↓ to move, Enter to switch.
    if (target?.id === 'repoSearch') {
      if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
        const rows = quickJumpRows();
        if (rows.length) {
          event.preventDefault();
          state.repoCursor =
            event.key === 'ArrowDown'
              ? Math.min(state.repoCursor + 1, rows.length - 1)
              : Math.max(state.repoCursor - 1, 0);
          paintRepoCursor(true);
        }
        return;
      }
      if (event.key === 'Enter') {
        const rows = quickJumpRows();
        const path = rows[state.repoCursor]?.dataset.repo;
        if (path) {
          event.preventDefault();
          state.query = '';
          state.repoCursor = 0;
          (target as HTMLInputElement).value = '';
          (target as HTMLInputElement).blur();
          void selectRepo(path);
        }
        return;
      }
      if (event.key === 'Escape') {
        event.preventDefault();
        state.query = '';
        state.repoCursor = 0;
        (target as HTMLInputElement).value = '';
        renderSidebarOnly();
        (target as HTMLInputElement).blur();
        return;
      }
    }

    if (meta && event.key.toLowerCase() === 'p') {
      event.preventDefault();
      if (state.sidebarCollapsed) {
        state.sidebarCollapsed = false;
        lsSet('knit.sidebar.collapsed', '0');
        applySidebarCollapsed();
      }
      const input = document.getElementById('repoSearch') as HTMLInputElement | null;
      state.repoCursor = 0;
      input?.focus();
      input?.select();
      paintRepoCursor();
      return;
    }

    if (meta && event.key.toLowerCase() === 'f' && state.tab === 'log' && !state.modal && !state.fullDiff) {
      event.preventDefault();
      const input = document.getElementById('commitSearch') as HTMLInputElement | null;
      input?.focus();
      input?.select();
      return;
    }

    if (meta && event.key.toLowerCase() === 'k') {
      event.preventDefault();
      const anchor = document.getElementById('cmdPaletteBtn') ?? document.getElementById('cmdSearch');
      if (anchor) {
        const repo = selectedRepo();
        const isProtected = Boolean(repo?.branch && (state.host?.protectedBranches ?? ['main', 'master']).includes(repo.branch));
        showPopover(anchor, 'pop-cmd', renderCommandPalette(repo, isProtected, currentCommit()), 340, 'right');
      }
      return;
    }

    if (meta && ['1', '2', '3', '4'].includes(event.key)) {
      event.preventDefault();
      const map: Record<string, Tab> = { '1': 'log', '2': 'changes', '3': 'console', '4': 'shelf' };
      void switchTab(map[event.key]);
      return;
    }

    if (meta && event.key === 'Enter' && target?.id === 'msgBox') {
      event.preventDefault();
      void submitCommit(false);
      return;
    }

    if (event.key === 'Enter' && target?.id === 'bmNewName') {
      event.preventDefault();
      void createBranchFromModal();
      return;
    }

    if (event.key === 'Enter' && target?.id === 'tagNewName') {
      event.preventDefault();
      void createTagFromModal();
      return;
    }

    if (target?.id === 'cmdPaletteInput' && (event.key === 'ArrowDown' || event.key === 'ArrowUp' || event.key === 'Enter')) {
      const list = document.getElementById('cmdPaletteList');
      if (list) {
        const visible = Array.from(list.querySelectorAll<HTMLButtonElement>('[data-cmd]')).filter(
          (b) => !b.hidden && !b.disabled,
        );
        if (visible.length) {
          event.preventDefault();
          const curIdx = Math.max(0, visible.findIndex((b) => b.classList.contains('active')));
          if (event.key === 'Enter') {
            visible[curIdx]?.click();
          } else {
            visible.forEach((b) => b.classList.remove('active'));
            const nextIdx = (curIdx + (event.key === 'ArrowDown' ? 1 : -1) + visible.length) % visible.length;
            visible[nextIdx].classList.add('active');
            visible[nextIdx].scrollIntoView({ block: 'nearest' });
          }
        }
      }
      return;
    }

    if (event.key === 'Enter' && target?.id === 'pickaxeInput') {
      event.preventDefault();
      document.getElementById('pickaxeApplyBtn')?.click();
      return;
    }

    if (event.key === 'Enter' && (target?.id === 'cloneUrl' || target?.id === 'cloneParentDir' || target?.id === 'cloneFolderName')) {
      event.preventDefault();
      document.getElementById('doCloneBtn')?.click();
      return;
    }

    if (event.key === 'Enter' && (target?.id === 'initParentDir' || target?.id === 'initName' || target?.id === 'initBranch')) {
      event.preventDefault();
      document.getElementById('doInitBtn')?.click();
      return;
    }

    if (event.key === 'Enter' && (target?.id === 'idNameInput' || target?.id === 'idEmailInput')) {
      event.preventDefault();
      document.getElementById('saveIdentityBtn')?.click();
      return;
    }

    if (state.fullDiff && !inInput && (event.key === 'ArrowLeft' || event.key === 'ArrowRight')) {
      event.preventDefault();
      void stepDiffFile(event.key === 'ArrowLeft' ? -1 : 1);
      return;
    }

    if (!inInput && !state.modal && !state.fullDiff && state.tab === 'log' && (event.key === 'ArrowDown' || event.key === 'ArrowUp')) {
      const commits = visibleCommitList();
      if (!commits.length) return;
      event.preventDefault();
      const next = Math.max(0, Math.min(commits.length - 1, currentCommitIndex() + (event.key === 'ArrowDown' ? 1 : -1)));
      if (next !== state.commitIndex || state.compare) {
        state.compare = null;
        state.selectedHashes.clear();
        state.imagePreview = null;
        state.commitIndex = next;
        state.filesHash = '';
        state.selectedFile = null;
        state.diff = null;
        state.blame = null;
        renderLogArea();
        document.querySelector(`.commit-row[data-commit="${next}"]`)?.scrollIntoView({ block: 'nearest' });
        void loadCommitFiles().then(() => {
          const first = state.commitFiles[0];
          if (first) void openCommitDiff(first);
        });
      }
    }
  });
}
