// Top-level DOM region orchestrators, modals, and error reporting.

import { IpcError } from './api';
import type { Tab } from './types';
import { renderTerminalBody, renderTerminalHeader, renderTerminalNoRepo } from './views/terminal';
import {
  disposeAllTerminals,
  disposeTerminal,
  fitTerminal,
  focusTerminal,
  hasTerminal,
  mountTerminal,
  setActiveTerminal,
  terminalRepo,
} from './terminal-xterm';
import { renderBlamePanel } from './views/blame';
import { renderBranchModal } from './views/branch';
import {
  renderChangesDiffPanel,
  renderChangesHead,
  renderChangesTreePanel,
  renderCommitBox,
  renderDiscardModal,
  stagedFiles,
} from './views/changes';
import { renderConsole, renderConsoleRows } from './views/console';
import { renderDetails } from './views/details';
import { renderFullDiffPage } from './views/fulldiff';
import { basenameOf, icon, langMeta, shortPath, tint } from './views/icons';
import {
  hasActiveLogFilters,
  logGraphWidth,
  renderLogBanner,
  renderLogFilters,
  renderLogFooter,
  renderLogRows,
  renderQuickChanges,
} from './views/log';
import { renderMergeModal } from './views/merge';
import { renderRootModal } from './views/popover';
import { renderRebaseModal } from './views/rebase';
import { renderReflogModal } from './views/reflog';
import { renderRepoModal } from './views/repo-modal';
import { renderSettingsModal } from './views/settings';
import { renderShelf } from './views/shelf';
import { renderSidebar } from './views/sidebar';
import { changeKey, dirtyTotal, esc } from './views/util';
import { renderWorktreeModal } from './views/worktree';
import {
  $,
  currentCommit,
  currentCommitIndex,
  currentLogFilter,
  DEFAULT_GLOBS,
  isExpanded,
  selectedRepo,
  showAllRows,
  state,
  visibleCommitList,
} from './state';
import { toast } from './ui-feedback';

function bindMergeSyncScroll(container: HTMLElement): void {
  const panes = Array.from(container.querySelectorAll<HTMLElement>('[data-merge-scroll]'));
  if (panes.length < 2) return;
  let syncing = false;
  for (const pane of panes) {
    pane.addEventListener('scroll', () => {
      if (syncing || !state.merge?.syncScroll) return;
      const max = pane.scrollHeight - pane.clientHeight;
      if (max <= 0) return;
      const ratio = pane.scrollTop / max;
      syncing = true;
      for (const other of panes) {
        if (other === pane) continue;
        const oMax = other.scrollHeight - other.clientHeight;
        if (oMax > 0) other.scrollTop = Math.round(ratio * oMax);
      }
      window.requestAnimationFrame(() => {
        syncing = false;
      });
    });
  }
}


let rebaseDragFrom = -1;
function bindRebaseDrag(container: HTMLElement): void {
  container.querySelectorAll<HTMLElement>('.rb-row').forEach((row) => {
    row.addEventListener('dragstart', () => {
      rebaseDragFrom = Number(row.dataset.rbIdx ?? -1);
    });
    row.addEventListener('dragover', (e) => {
      e.preventDefault();
      row.classList.add('drag-over');
    });
    row.addEventListener('dragleave', () => row.classList.remove('drag-over'));
    row.addEventListener('drop', (e) => {
      e.preventDefault();
      row.classList.remove('drag-over');
      const to = Number(row.dataset.rbIdx ?? -1);
      if (state.rebase && rebaseDragFrom >= 0 && to >= 0 && rebaseDragFrom !== to) {
        const [moved] = state.rebase.items.splice(rebaseDragFrom, 1);
        if (moved) state.rebase.items.splice(to, 0, moved);
        renderModal();
      }
      rebaseDragFrom = -1;
    });
  });
}


// --- modals & confirm -----------------------------------------------------

export function closeModal(): void {
  if (state.modal?.kind === 'confirm') {
    const res = state.modal.data.resolve;
    state.modal = null;
    renderModal();
    res(false);
    return;
  }
  state.modal = null;
  state.merge = null;
  state.branchModal = null;
  state.reflog = null;
  state.repoModal = null;
  state.rebase = null;
  state.worktree = null;
  renderModal();
}

export function askConfirm(title: string, message: string, danger = false): Promise<boolean> {
  if (danger && state.host && state.host.confirmDangerous === false) {
    return Promise.resolve(true);
  }
  return new Promise((resolve) => {
    if (state.modal?.kind === 'confirm') state.modal.data.resolve(false);
    state.modal = { kind: 'confirm', data: { title, message, danger, resolve } };
    renderModal();
  });
}

export function answerConfirm(ok: boolean): void {
  if (state.modal?.kind !== 'confirm') return;
  const resolve = state.modal.data.resolve;
  state.modal = null;
  renderModal();
  resolve(ok);
}

export function renderModal(): void {
  const root = document.getElementById('modalRoot');
  if (!root) return;
  const m = state.modal;
  const repo = selectedRepo();
  if (!m) {
    root.innerHTML = '';
    return;
  }
  if (m.kind === 'confirm') {
    const { title, message, danger } = m.data;
    root.innerHTML = `
      <div class="modal-backdrop" data-modal-backdrop="1">
        <div class="modal" role="dialog" aria-modal="true" aria-label="${esc(title)}">
          <div class="modal-head">
            <span class="modal-head-icon${danger ? ' danger' : ''}">${icon(danger ? 'undo' : 'check')}</span>
            <span class="modal-head-text">
              <span class="modal-title">${esc(title)}</span>
            </span>
          </div>
          <div class="modal-body">
            <div style="font-size:11.5px;color:var(--text-soft);line-height:1.6;white-space:pre-wrap">${esc(message)}</div>
          </div>
          <div class="modal-foot">
            <span class="spacer"></span>
            <button class="btn" type="button" id="confirmCancel">取消</button>
            <button class="btn ${danger ? 'danger' : 'primary'}" type="button" id="confirmOk">确定</button>
          </div>
        </div>
      </div>`;
    return;
  }
  if (m.kind === 'discard' && repo) {
    root.innerHTML = renderDiscardModal(repo, m.data.targets);
    return;
  }
  if (m.kind === 'root' && state.host) {
    const allGlobs = Array.from(new Set([...DEFAULT_GLOBS, ...state.host.excludeGlobs]));
    root.innerHTML = renderRootModal(
      state.host.root,
      allGlobs,
      state.host.excludeGlobs,
      state.excluded,
      state.host.extraRoots ?? [],
    );
    return;
  }
  if (m.kind === 'merge' && state.merge) {
    root.innerHTML = renderMergeModal({
      state: state.merge.state,
      segments: state.merge.segments,
      choices: state.merge.choices,
      activeBlock: state.merge.active,
      editMode: state.merge.editMode,
      customText: state.merge.customText,
      syncScroll: state.merge.syncScroll,
    });
    if (state.merge.syncScroll && !state.merge.state.binary) bindMergeSyncScroll(root);
    return;
  }
  if (m.kind === 'branch' && state.branchModal && repo) {
    root.innerHTML = renderBranchModal({
      repo,
      tab: state.branchModal.tab,
      refs: state.branchModal.refs,
      remotes: state.branchModal.remotes,
      protectedBranches: state.host?.protectedBranches ?? ['main', 'master'],
      defaultStart: currentCommit()?.shortHash ?? 'HEAD',
      busy: state.branchModal.busy,
      filter: state.branchModal.filter,
      editingRemote: state.branchModal.editingRemote,
      editingBranch: state.branchModal.editingBranch,
    });
    return;
  }
  if (m.kind === 'identity' && repo) {
    const { name, email, saving } = m.data;
    root.innerHTML = `
      <div class="modal-backdrop" data-modal-backdrop="1">
        <div class="modal" role="dialog" aria-modal="true" aria-label="配置 Git 提交身份">
          <div class="modal-head">
            <span class="modal-head-icon">${icon('user')}</span>
            <span class="modal-head-text">
              <span class="modal-title">配置 Git 提交身份</span>
              <span class="modal-sub">Git 提交前需要设置 user.name 与 user.email（${esc(repo.name)}）</span>
            </span>
          </div>
          <div class="modal-body">
            <div class="field-group">
              <label class="field-label" for="idNameInput">用户名（user.name）</label>
              <input class="field-input" id="idNameInput" value="${esc(name)}" placeholder="例：Zhang San" autocomplete="off" spellcheck="false">
            </div>
            <div class="field-group">
              <label class="field-label" for="idEmailInput">邮箱（user.email）</label>
              <input class="field-input" id="idEmailInput" value="${esc(email)}" placeholder="例：you@example.com" autocomplete="off" spellcheck="false">
            </div>
            <label class="check-wrap" style="margin-top:4px">
              <input type="checkbox" id="idGlobalCheck" checked>
              <span class="check-box">${icon('check')}</span>
              <span>写入全局 Git 配置（--global，所有仓库生效）</span>
            </label>
          </div>
          <div class="modal-foot">
            <span class="spacer"></span>
            <button class="btn" type="button" data-modal-close="1">取消</button>
            <button class="btn primary" type="button" id="saveIdentityBtn" ${saving ? 'disabled' : ''}>${
              saving ? '保存并提交中…' : '保存并继续提交'
            }</button>
          </div>
        </div>
      </div>`;
    return;
  }
  if (m.kind === 'settings' && state.host) {
    const theme = document.documentElement.dataset.theme === 'dark' ? 'dark' : 'light';
    root.innerHTML = renderSettingsModal({
      host: state.host,
      theme,
      saving: m.saving,
    });
    return;
  }
  if (m.kind === 'reflog' && state.reflog && repo) {
    root.innerHTML = renderReflogModal({
      repo,
      entries: state.reflog.entries,
      loading: state.reflog.loading,
      busy: state.reflog.busy,
    });
    return;
  }
  if (m.kind === 'repo' && state.repoModal) {
    root.innerHTML = renderRepoModal({
      tab: state.repoModal.tab,
      defaultParentDir: state.host?.root ?? '',
      busy: state.repoModal.busy,
    });
    return;
  }
  if (m.kind === 'rebase' && state.rebase) {
    root.innerHTML = renderRebaseModal(state.rebase.onto, state.rebase.items, state.rebase.busy);
    bindRebaseDrag(root);
    return;
  }
  if (m.kind === 'worktree' && state.worktree && repo) {
    root.innerHTML = renderWorktreeModal(
      repo.name,
      state.worktree.items,
      currentCommit()?.shortHash ?? 'HEAD',
      state.worktree.busy,
      state.selectedPath,
    );
    return;
  }
  root.innerHTML = '';
}


// --- rendering ------------------------------------------------------------

export function renderSidebarOnly(): void {
  const repo = selectedRepo();
  const rootPath = state.host?.root ?? '';
  const extraRoots = state.host?.extraRoots ?? [];
  const rootNameEl = document.getElementById('rootName');
  const rootPathEl = document.getElementById('rootPath');
  if (rootNameEl) {
    rootNameEl.textContent = rootPath
      ? basenameOf(rootPath)
      : extraRoots.length
        ? `${extraRoots.length} 个附加目录`
        : '选择工作区根目录';
  }
  if (rootPathEl) {
    rootPathEl.textContent = rootPath
      ? shortPath(rootPath)
      : extraRoots.length
        ? '未设置主根目录 · 点击管理附加目录'
        : '尚未设置根目录，点击选择…';
  }

  const side = renderSidebar({
    repos: state.repos,
    excluded: state.excluded,
    excludedOpen: state.excludedOpen,
    query: state.query,
    selectedId: repo?.id ?? '',
    lastRefresh: state.lastRefresh,
    rootPath,
    extraRootsCount: extraRoots.length,
    gitAvailable: state.host?.gitAvailable !== false,
    repoFilter: state.repoFilter,
    repoSort: state.repoSort,
  });

  const fetchAllBtn = document.getElementById('fetchAllBtn') as HTMLButtonElement | null;
  if (fetchAllBtn) {
    fetchAllBtn.disabled = state.fetchAllBusy || side.activeCount === 0;
    fetchAllBtn.classList.toggle('busy', state.fetchAllBusy);
  }

  const searchInput = document.getElementById('repoSearch') as HTMLInputElement | null;
  if (searchInput) {
    searchInput.placeholder = `搜索 ${side.activeCount} 个仓库`;
    if (searchInput.value !== state.query) searchInput.value = state.query;
  }
  const searchClear = document.getElementById('repoSearchClear');
  if (searchClear) searchClear.hidden = !state.query;

  $('#repoListMeta').innerHTML = side.meta;
  $('#repoList').innerHTML = side.html;
  $('#sidebarFoot').innerHTML = side.foot;
}

export function applySidebarCollapsed(): void {
  const ws = document.getElementById('workspace');
  if (ws) ws.classList.toggle('sidebar-collapsed', state.sidebarCollapsed);
  const btn = document.getElementById('sidebarToggle');
  if (btn) {
    const label = state.sidebarCollapsed ? '展开工作区' : '收起工作区';
    btn.title = label;
    btn.setAttribute('aria-label', label);
    btn.setAttribute('aria-expanded', String(!state.sidebarCollapsed));
  }
}

export function renderTopBarState(): void {
  const repo = selectedRepo();
  const fetchBtn = document.getElementById('fetchBtn') as HTMLButtonElement | null;
  const pullBtn = document.getElementById('pullBtn') as HTMLButtonElement | null;
  const pushBtn = document.getElementById('pushBtn') as HTMLButtonElement | null;
  const branchMgrBtn = document.getElementById('branchMgrBtn') as HTMLButtonElement | null;
  const pullBadge = document.getElementById('pullBadge');
  const pushBadge = document.getElementById('pushBadge');
  const topRepo = document.getElementById('topRepo');
  const topRepoIcon = document.getElementById('topRepoIcon');
  const topRepoName = document.getElementById('topRepoName');
  if (topRepoName) topRepoName.textContent = repo ? repo.name : '未选择';
  if (topRepoIcon) {
    if (repo) {
      const lm = langMeta(repo.lang);
      topRepoIcon.textContent = lm.short;
      topRepoIcon.style.background = tint(lm.color, 0.13);
      topRepoIcon.style.color = lm.color;
      topRepoIcon.style.borderColor = tint(lm.color, 0.17);
    } else {
      topRepoIcon.textContent = '—';
      topRepoIcon.style.background = '';
      topRepoIcon.style.color = '';
      topRepoIcon.style.borderColor = '';
    }
  }
  if (topRepo) {
    topRepo.classList.toggle('empty', !repo);
    topRepo.title = repo
      ? `当前仓库：${repo.path}（右侧 Fetch / Pull / Push / 分支操作仅作用于该仓库）`
      : '尚未选择仓库';
  }
  for (const btn of [fetchBtn, pullBtn, pushBtn, branchMgrBtn]) {
    if (btn) btn.disabled = !repo;
  }
  if (fetchBtn) fetchBtn.classList.toggle('busy', state.remoteBusy === 'fetch');
  if (pullBtn) pullBtn.classList.toggle('busy', state.remoteBusy === 'pull');
  if (pushBtn) pushBtn.classList.toggle('busy', state.remoteBusy === 'push');
  if (pullBadge) {
    const behind = repo?.behind ?? 0;
    pullBadge.hidden = behind <= 0;
    pullBadge.textContent = behind > 0 ? `↓${behind}` : '';
  }
  if (pushBadge) {
    const ahead = repo?.ahead ?? 0;
    pushBadge.hidden = ahead <= 0;
    pushBadge.textContent = ahead > 0 ? `↑${ahead}` : '';
  }
}

export function renderViewBar(): void {
  const repo = selectedRepo();
  const count = state.changes.length || (repo ? dirtyTotal(repo) : 0);

  const projectIcon = document.getElementById('tabProjectIcon');
  const projectName = document.getElementById('tabProjectName');
  const projectBranch = document.getElementById('tabProjectBranch');
  const viewBranchName = document.getElementById('viewBranchName');
  const viewChangesCount = document.getElementById('viewChangesCount');
  const right = document.getElementById('viewbarRight');

  if (repo) {
    const lm = langMeta(repo.lang);
    if (projectIcon) {
      projectIcon.textContent = lm.short;
      projectIcon.style.background = tint(lm.color, 0.13);
      projectIcon.style.color = lm.color;
      projectIcon.style.borderColor = tint(lm.color, 0.16);
    }
    if (projectName) projectName.textContent = repo.name;
    const br = repo.branch ?? (repo.detached ? 'detached' : 'HEAD');
    if (projectBranch) projectBranch.innerHTML = `${icon('branch')}<span>${esc(br)}</span>`;
    if (viewBranchName) viewBranchName.textContent = state.branchAll ? 'all' : br;
  }

  if (viewChangesCount) {
    viewChangesCount.textContent = String(count);
    viewChangesCount.classList.toggle('zero', count === 0);
  }

  const tabs: [string, Tab][] = [
    ['viewTabLog', 'log'],
    ['viewTabChanges', 'changes'],
    ['viewTabConsole', 'console'],
    ['viewTabShelf', 'shelf'],
  ];
  for (const [id, tab] of tabs) {
    const el = document.getElementById(id);
    if (el) {
      const on = state.tab === tab;
      el.classList.toggle('active', on);
      el.setAttribute('aria-selected', String(on));
    }
  }

  if (right) {
    if (state.busy) {
      right.innerHTML = `<span style="color:var(--accent-strong)">${esc(state.busy)}</span>`;
    } else if (!repo) {
      right.innerHTML = `<span class="vb-clean">未选择仓库</span>`;
    } else if (count > 0) {
      const conf = state.changes.filter((f) => f.conflict).length || repo.dirty.conflicted;
      right.innerHTML = conf
        ? `<span style="color:var(--red);font-weight:550">${conf} 个冲突 · ${count} 个未提交更改</span>`
        : `<span>${count} 个未提交更改</span>`;
    } else {
      right.innerHTML = `<span class="vb-clean">工作区干净</span>`;
    }
  }
}

export function applyViewModeClasses(): void {
  const ws = $('#workspace');
  const logPane = $('#logPane');
  const changesView = $('#changesView');
  const auxView = $('#auxView');
  const isChanges = state.tab === 'changes';
  const isAux = state.tab === 'console' || state.tab === 'shelf';

  ws.classList.toggle('changes-mode', isChanges);
  ws.classList.toggle('aux-mode', isAux);
  logPane.classList.toggle('changes-mode', isChanges);
  logPane.classList.toggle('aux-mode', isAux);
  changesView.hidden = !isChanges;
  auxView.hidden = !isAux;
}


export function renderLogArea(): void {
  const repo = selectedRepo();
  const listEl = $('#commitList');
  if (!repo) {
    const hasWorkspace = Boolean(state.host?.root) || (state.host?.extraRoots?.length ?? 0) > 0;
    $('#logFilters').innerHTML = '';
    $('#logBanner').innerHTML =
      state.host?.gitAvailable === false
        ? `<div class="filter-banner"><span style="color:var(--red)">${icon('x')} 未检测到 Git，请先安装 Git for Windows（git-scm.com）并确保 git 在 PATH 中</span></div>`
        : '';
    listEl.innerHTML = hasWorkspace
      ? `<div class="empty-log"><span class="empty-icon">${icon('folder')}</span><strong>还没有选中仓库</strong><span>在左侧工作区选择一个仓库开始</span></div>`
      : `<div class="empty-log"><span class="empty-icon">${icon('folder')}</span><strong>欢迎使用 Knit</strong><span>先选择一个代码根目录，自动发现并管理其中的 Git 仓库；也可以直接添加已有仓库</span>
          <span style="display:inline-flex;gap:6px;margin-top:8px">
            <button class="btn primary" type="button" data-action="change-root">选择根目录</button>
            <button class="btn" type="button" data-action="add-root">${icon('plus')} 添加目录 / 仓库</button>
          </span></div>`;
    $('#logFoot').innerHTML = '';
    $('#quickChanges').innerHTML = '';
    return;
  }

  const commitSearch = document.getElementById('commitSearch') as HTMLInputElement | null;
  if (commitSearch && commitSearch.value !== state.filterQuery) commitSearch.value = state.filterQuery;
  const clearBtn = document.getElementById('commitSearchClear');
  if (clearBtn) clearBtn.hidden = !state.filterQuery;

  const commits = visibleCommitList();
  const filter = currentLogFilter(commits);
  const pane = document.getElementById('logPane');
  if (pane) pane.style.setProperty('--graph-w', `${logGraphWidth(commits)}px`);
  $('#logFilters').innerHTML = renderLogFilters(repo, filter);
  const gitWarnBanner =
    state.host?.gitAvailable === false
      ? `<div class="filter-banner"><span style="color:var(--red)">${icon('x')} 未检测到 Git，请先安装 Git for Windows（git-scm.com）并确保 git 在 PATH 中</span></div>`
      : '';
  $('#logBanner').innerHTML = gitWarnBanner + renderLogBanner(filter);

  const prevScrollTop = listEl.scrollTop || state.logScrollTop;
  listEl.innerHTML = renderLogRows(repo, commits, currentCommitIndex(), {
    query: state.filterQuery,
    filterPath: state.fileFilter,
    filtering: hasActiveLogFilters(filter),
    scrollTop: prevScrollTop,
    viewportHeight: listEl.clientHeight || 600,
    hasMore: filter.hasMore,
    loadingMore: filter.loadingMore,
    selectedHashes: state.selectedHashes,
  });
  if (prevScrollTop > 0) listEl.scrollTop = prevScrollTop;

  $('#logFoot').innerHTML = renderLogFooter(filter);

  const qc = renderQuickChanges(repo, state.changes, state.draft);
  const qcEl = $('#quickChanges');
  qcEl.className = qc.className;
  qcEl.innerHTML = qc.html;
  if (qc.clickable) {
    qcEl.setAttribute('data-action', 'open-changes');
    qcEl.setAttribute('role', 'button');
    qcEl.setAttribute('tabindex', '0');
  } else {
    qcEl.removeAttribute('data-action');
    qcEl.removeAttribute('role');
    qcEl.removeAttribute('tabindex');
  }
}

export function renderDetailsArea(): void {
  const details = $('#details');
  const repo = selectedRepo();
  if (!repo) {
    details.innerHTML = `<div class="empty-details"><span class="empty-icon">${icon('branch')}</span><strong>选择一个仓库</strong><span>选中仓库后这里会显示提交详情与并排 diff。</span></div>`;
    return;
  }
  const blameHtml = state.blame ? renderBlamePanel(state.blame) : null;
  details.innerHTML = renderDetails({
    commit: state.compare ? null : currentCommit(),
    compare: state.compare,
    repo,
    allCommits: state.commits,
    files: state.commitFiles,
    selectedFile: state.selectedFile,
    collapsedFolders: state.detailCollapsed,
    loadingFiles: state.busy === '读取文件列表…',
    diff: state.diff,
    diffMode: state.diffMode,
    ignoreWhitespace: state.ignoreWhitespace,
    expanded: isExpanded('commit'),
    loadingDiff: state.busy === '读取 diff…',
    renderAllRows: showAllRows('commit'),
    blameHtml,
    imagePreview: state.imagePreview,
    imageMode: state.imageMode,
    imageSlider: state.imageSlider,
  });
}

export function renderChangesArea(): void {
  const repo = selectedRepo();
  const head = $('#changesViewHead');
  const treePanel = $('#changesTreePanel');
  const diffPanel = $('#changesDiffPanel');
  const composer = $('#composer');

  if (!repo) {
    head.innerHTML = '';
    treePanel.innerHTML = `<div class="cv-clean-state">${icon('branch')}<span>选择一个仓库</span></div>`;
    diffPanel.innerHTML = '';
    composer.innerHTML = '';
    composer.hidden = true;
    return;
  }

  head.innerHTML = renderChangesHead({
    repo,
    files: state.changes,
    opState: state.opState,
    rebaseInProgress: Boolean(state.rebaseState?.inProgress),
    rebaseMsgNum: state.rebaseState?.msgNum ?? 0,
    rebaseEnd: state.rebaseState?.end ?? 0,
  });
  treePanel.innerHTML = renderChangesTreePanel(state.changes, state.selectedChangeKey, state.worktreeCollapsed);
  const selectAll = document.getElementById('selectAllChanges') as HTMLInputElement | null;
  if (selectAll) {
    const stagedCount = stagedFiles(state.changes).length;
    selectAll.indeterminate = stagedCount > 0 && stagedCount < state.changes.length;
  }

  const blameHtml = state.blame ? renderBlamePanel(state.blame) : null;
  diffPanel.innerHTML = renderChangesDiffPanel({
    files: state.changes,
    selectedKey: state.selectedChangeKey,
    diff: state.changeDiff,
    diffMode: state.diffMode,
    ignoreWhitespace: state.ignoreWhitespace,
    expanded: isExpanded('workdir'),
    loading: state.busy === '读取 diff…',
    renderAllRows: showAllRows('workdir'),
    blameHtml,
    selectedLines: state.selectedDiffLines,
    imagePreview: state.imagePreview,
    imageMode: state.imageMode,
    imageSlider: state.imageSlider,
  });

  if (!state.changes.length && !state.amend) {
    composer.innerHTML = '';
    composer.hidden = true;
  } else {
    composer.hidden = false;
    const prevMsg = document.getElementById('msgBox') as HTMLTextAreaElement | null;
    const wasFocused = Boolean(prevMsg && document.activeElement === prevMsg);
    const selStart = prevMsg?.selectionStart ?? state.msg.length;
    const selEnd = prevMsg?.selectionEnd ?? state.msg.length;
    composer.innerHTML = renderCommitBox({
      repo,
      files: state.changes,
      message: state.msg,
      amend: state.amend,
      allowNoVerify: Boolean(state.host?.allowNoVerify),
      noVerify: state.noVerify,
      draft: state.draft,
      busy: state.busy === '提交中…',
    });
    if (wasFocused) {
      const nextMsg = document.getElementById('msgBox') as HTMLTextAreaElement | null;
      if (nextMsg) {
        nextMsg.focus({ preventScroll: true });
        nextMsg.setSelectionRange(selStart, selEnd);
      }
    }
  }
}

export function renderAuxArea(): void {
  const aux = $('#auxView');
  if (state.tab === 'console') {
    aux.innerHTML = renderConsole(state.console);
  } else if (state.tab === 'shelf') {
    aux.innerHTML = renderShelf(state.shelf);
  }
}

export function renderConsoleOnly(): void {
  if (state.tab !== 'console') return;
  const list = document.getElementById('consoleList');
  if (list) list.innerHTML = renderConsoleRows(state.console);
}

export function renderFullDiffOnly(): void {
  const app = $('#app');
  const page = $('#fullDiffPage');
  app.classList.toggle('diff-mode', state.fullDiff);
  page.hidden = !state.fullDiff;
  if (!state.fullDiff) {
    page.innerHTML = '';
    return;
  }
  const repo = selectedRepo();
  if (!repo) return;

  const isWorktree = state.fullDiffSource === 'worktree';
  const files = isWorktree ? state.changes : state.commitFiles;
  const file = isWorktree
    ? state.changes.find((f) => changeKey(f) === state.selectedChangeKey) ?? state.changes[0] ?? null
    : state.selectedFile ?? state.commitFiles[0] ?? null;
  const fileIndex = file ? files.findIndex((f) => (isWorktree ? changeKey(f) === changeKey(file) : f.path === file.path)) : -1;
  const blameHtml = state.blame ? renderBlamePanel(state.blame) : null;

  page.innerHTML = renderFullDiffPage({
    repo,
    source: state.fullDiffSource,
    returnTab: state.tab === 'changes' ? 'changes' : 'log',
    commit: currentCommit(),
    files,
    fileIndex,
    file,
    diff: isWorktree ? state.changeDiff : state.diff,
    mode: state.diffMode,
    ignoreWhitespace: state.ignoreWhitespace,
    expanded: isExpanded(isWorktree ? 'workdir' : 'commit'),
    loading: state.busy === '读取 diff…',
    renderAllRows: showAllRows(isWorktree ? 'workdir' : 'commit'),
    blameHtml,
    selectedLines: isWorktree ? state.selectedDiffLines : undefined,
    imagePreview: state.imagePreview,
    imageMode: state.imageMode,
    imageSlider: state.imageSlider,
  });
}

export function renderTerminalOnly(focusInput = false): void {
  const terminal = document.getElementById('terminal');
  const splitter = document.getElementById('termSplitter');
  if (!terminal) return;
  const repo = selectedRepo();
  if (!repo) {
    disposeAllTerminals();
    terminal.className = 'terminal-drawer collapsed';
    terminal.innerHTML = renderTerminalNoRepo();
    if (splitter) splitter.classList.add('hidden');
    return;
  }

  // Panes belong to the selected repo; drop any left from a previous one.
  for (const tab of state.termTabs) {
    if (hasTerminal(tab.id) && terminalRepo(tab.id) !== repo.path) disposeTerminal(tab.id);
  }

  if (!document.getElementById('termBody') || !terminal.querySelector('.term-head')) {
    terminal.innerHTML = renderTerminalHeader(
      repo,
      currentCommit(),
      state.termOpen,
      state.termTabs,
      state.activeTermTab,
    ) + renderTerminalBody();
  } else {
    const head = terminal.querySelector('.term-head');
    if (head) {
      const scrollLeft = head.querySelector<HTMLElement>('.term-tabs')?.scrollLeft ?? 0;
      head.outerHTML = renderTerminalHeader(
        repo,
        currentCommit(),
        state.termOpen,
        state.termTabs,
        state.activeTermTab,
      );
      const tabs = terminal.querySelector<HTMLElement>('.term-head .term-tabs');
      if (tabs) tabs.scrollLeft = scrollLeft;
    }
  }

  for (const tab of state.termTabs) {
    if (!hasTerminal(tab.id)) mountTerminal(tab.id, repo.path);
  }
  let active = state.activeTermTab;
  if (!state.termTabs.some((tab) => tab.id === active)) {
    active = state.termTabs[0]?.id ?? '';
    state.activeTermTab = active;
  }
  setActiveTerminal(active);
  terminal.querySelector<HTMLElement>('.term-tab-wrap.active')
    ?.scrollIntoView({ block: 'nearest', inline: 'nearest' });
  const empty = document.getElementById('termEmpty');
  if (empty) empty.hidden = state.termTabs.length > 0;

  terminal.className = `terminal-drawer ${state.termOpen ? 'open' : 'collapsed'}`;
  if (splitter) splitter.classList.toggle('hidden', !state.termOpen);
  if (!state.termOpen) {
    const focused = document.activeElement;
    if (focused instanceof HTMLElement && focused.closest('.term-xterm')) focused.blur();
  }
  if (state.termOpen && active) {
    fitTerminal(active);
    if (focusInput) focusTerminal(active);
  }
}

export function render(): void {
  applySidebarCollapsed();
  renderTopBarState();
  renderSidebarOnly();
  renderViewBar();
  applyViewModeClasses();
  if (state.tab === 'log') {
    renderLogArea();
    renderDetailsArea();
  } else if (state.tab === 'changes') {
    renderChangesArea();
  } else {
    renderAuxArea();
  }
  renderFullDiffOnly();
  renderTerminalOnly();
}

export function refreshLogRowsOnly(): void {
  const repo = selectedRepo();
  const list = document.getElementById('commitList');
  if (!repo || !list || state.tab !== 'log') return;
  const commits = visibleCommitList();
  const filter = currentLogFilter(commits);
  const pane = document.getElementById('logPane');
  if (pane) pane.style.setProperty('--graph-w', `${logGraphWidth(commits)}px`);
  list.innerHTML = renderLogRows(repo, commits, currentCommitIndex(), {
    query: state.filterQuery,
    filterPath: state.fileFilter,
    filtering: hasActiveLogFilters(filter),
    scrollTop: list.scrollTop,
    viewportHeight: list.clientHeight || 600,
    hasMore: filter.hasMore,
    loadingMore: filter.loadingMore,
    selectedHashes: state.selectedHashes,
  });
}


export function report(error: unknown): void {
  const message = error instanceof IpcError ? error.message : error instanceof Error ? error.message : String(error);
  toast(message, 'error');
  console.error(error);
  if (state.tab === 'console') {
    state.console.push({ cmd: `✗ ${message}`, ms: 0, ok: false });
    renderConsoleOnly();
  }
}
