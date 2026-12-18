// Repository selection, log/diff/changes data loading, scan, and tab switching.

import { api, isAbortError } from '../api';
import type { DiffFile, FileEntry, Tab } from '../types';
import { loadDraft, loadUi } from '../draft';
import { LOG_INITIAL_LIMIT, LOG_PAGE_SIZE, renderLogBanner } from '../views/log';
import { visibleRepos } from '../views/sidebar';
import { baseName, changeKey } from '../views/util';
import {
  $,
  currentCommit,
  currentLogFilter,
  diffKey,
  diffRequest,
  mergeScanned,
  nextDiffAbort,
  repoLoad,
  selectedRepo,
  state,
  updateRepo,
  visibleCommitList,
} from '../state';
import { closePopover, toast } from '../ui-feedback';
import { addTerminalTab, resetTerminalTabs } from '../terminal-session';
import {
  refreshLogRowsOnly,
  render,
  renderChangesArea,
  renderDetailsArea,
  renderFullDiffOnly,
  renderLogArea,
  renderModal,
  renderSidebarOnly,
  renderTopBarState,
  renderViewBar,
  report,
} from '../render';

// Immutable commit data caches: commit hashes and diffs are content-addressed,
// so revisiting a commit (or switching repos back and forth) can paint instantly.
// Cleared whenever history/worktree writes may have changed what we cached.
const commitFilesCache = new Map<string, FileEntry[]>();
const commitDiffCache = new Map<string, DiffFile>();
const commitStatsInFlight = new Set<string>();
const MAX_COMMIT_DIFF_CACHE = 96;

let logRequestId = 0;

const timeFilterSince = (): string | undefined => {
  if (state.timeFilter === 'all') return undefined;
  const span =
    state.timeFilter === 'today'
      ? 86_400_000
      : state.timeFilter === 'week'
        ? 7 * 86_400_000
        : 30 * 86_400_000;
  return new Date(Date.now() - span).toISOString();
};

export function resetLogScroll(): void {
  state.logScrollTop = 0;
  const list = document.getElementById('commitList');
  if (list) list.scrollTop = 0;
}

const filesCacheKey = (repoPath: string, hash: string): string => `${repoPath}\u0000${hash}`;
const diffCacheKey = (
  repoPath: string,
  revKey: string,
  file: FileEntry,
  ignoreWhitespace: boolean,
  contextLines: number,
): string =>
  `${repoPath}\u0000${revKey}\u0000${file.path}\u0000${file.oldPath ?? ''}\u0000${ignoreWhitespace ? 1 : 0}\u0000${contextLines}`;

function rememberDiff(key: string, diff: DiffFile): void {
  commitDiffCache.set(key, diff);
  if (commitDiffCache.size > MAX_COMMIT_DIFF_CACHE) {
    const oldest = commitDiffCache.keys().next().value;
    if (oldest !== undefined) commitDiffCache.delete(oldest);
  }
}

function clearCommitCaches(): void {
  commitFilesCache.clear();
  commitDiffCache.clear();
  commitStatsInFlight.clear();
}

const filesPendingStats = (files: FileEntry[]): boolean =>
  files.some((file) => file.additions < 0 || file.deletions < 0);

function ensureCommitFileStats(
  repoPath: string,
  hash: string,
  token: number,
  cacheKey: string,
  requestKey: string,
): void {
  if (commitStatsInFlight.has(requestKey)) return;
  commitStatsInFlight.add(requestKey);
  void api
    .logFileStats(repoPath, hash)
    .then((full) => {
      commitStatsInFlight.delete(requestKey);
      if (
        token !== repoLoad.token ||
        state.selectedPath !== repoPath ||
        currentCommit()?.hash !== hash ||
        state.filesHash !== hash
      ) {
        return;
      }
      commitFilesCache.set(cacheKey, full);
      state.commitFiles = full;
      if (state.selectedFile) {
        const matched =
          full.find(
            (f) => f.path === state.selectedFile?.path && (f.oldPath ?? '') === (state.selectedFile?.oldPath ?? ''),
          ) ?? full.find((f) => f.path === state.selectedFile?.path);
        if (matched) state.selectedFile = matched;
      }
      if (state.tab === 'log' && !state.blame) renderDetailsArea();
      if (state.fullDiff) renderFullDiffOnly();
    })
    .catch(() => {
      commitStatsInFlight.delete(requestKey);
    });
}

export async function refreshRebaseState(): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  const token = repoLoad.token;
  try {
    const result = await api.rebaseState(repo.path);
    if (token !== repoLoad.token || repo.path !== state.selectedPath) return;
    state.rebaseState = result;
    if (state.tab === 'log') {
      const commits = visibleCommitList();
      $('#logBanner').innerHTML = renderLogBanner(currentLogFilter(commits));
    }
  } catch {
    if (token === repoLoad.token && repo.path === state.selectedPath) state.rebaseState = null;
  }
}


export async function loadShelf(): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  const token = repoLoad.token;
  try {
    const items = await api.shelfList(repo.path);
    if (token === repoLoad.token && repo.path === state.selectedPath) state.shelf = items;
  } catch (error) {
    if (token === repoLoad.token && repo.path === state.selectedPath) report(error);
  }
}


export async function selectRepo(path: string): Promise<void> {
  if (!path) return;
  const token = ++repoLoad.token;
  state.selectedPath = path;
  state.fullDiff = false;
  state.commitIndex = 0;
  state.commits = [];
  state.logHasMore = false;
  state.logNextCursor = '';
  state.logLoadingMore = false;
  state.logLoading = true;
  state.logScrollTop = 0;
  state.commitFiles = [];
  state.filesHash = '';
  state.selectedFile = null;
  state.detailCollapsed = new Set();
  state.worktreeCollapsed = new Set();
  state.diff = null;
  state.fileFilter = null;
  state.filterQuery = '';
  state.pickaxeQuery = '';
  state.pickaxeRegex = false;
  state.authorFilter = '';
  state.timeFilter = 'all';
  state.branchAll = false;
  state.selectedHashes = new Set();
  state.compare = null;
  state.changes = [];
  state.opState = '';
  state.noVerify = false;
  state.selectedChangeKey = '';
  state.changeDiff = null;
  state.selectedDiffLines = new Set();
  state.lastLineSelect = null;
  state.imagePreview = null;
  state.expanded = {};
  state.renderAll = {};
  state.merge = null;
  state.branchModal = null;
  state.reflog = null;
  state.repoModal = null;
  state.rebase = null;
  state.rebaseState = null;
  state.worktree = null;
  state.blame = null;
  state.modal = null;
  state.shelf = [];
  await resetTerminalTabs();
  if (token !== repoLoad.token) return;
  state.amend = false;
  state.noVerify = false;
  if (state.termOpen) addTerminalTab();
  closePopover();
  renderModal();

  const repo = selectedRepo();
  if (repo) {
    void api.setSelected(repo.id).catch(() => undefined);
    const ui = loadUi(repo.id);
    state.diffMode = ui.diffMode ?? (state.host?.diffMode as 'split' | 'unified') ?? 'split';
    state.ignoreWhitespace = ui.ignoreWhitespace ?? false;
    const draft = loadDraft(repo.id);
    state.draft = draft;
    state.msg = draft?.text ?? '';
  }
  render();
  // On the Log tab the changes list has no UI dependency on the log/diff
  // pipeline, so fetch it concurrently instead of adding another round-trip.
  const changesTask = state.tab === 'log' ? loadChanges() : null;
  await loadLog();
  if (token !== repoLoad.token) return;
  const firstFile = state.commitFiles[0];
  if (firstFile) await openCommitDiff(firstFile);
  if (token !== repoLoad.token) return;
  if (changesTask) await changesTask;
  else await loadChanges();
  if (token !== repoLoad.token) return;
  if (state.tab === 'shelf') await loadShelf();
  if (token !== repoLoad.token) return;
  void refreshRebaseState();
  render();
}

export async function loadLog(limit = LOG_INITIAL_LIMIT): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  const token = repoLoad.token;
  const requestId = ++logRequestId;
  if (state.commits.length === 0) state.logLoading = true;
  try {
    const result = await api.log(repo.path, limit, {
      branch: !state.branchAll && repo.branch ? repo.branch : undefined,
      all: state.branchAll,
      filterPath: state.fileFilter ?? undefined,
      pickaxe: state.pickaxeQuery.trim() || undefined,
      pickaxeRegex: state.pickaxeRegex || undefined,
      author: state.authorFilter || undefined,
      since: timeFilterSince(),
      query: state.filterQuery.trim() || undefined,
    });
    if (token !== repoLoad.token || requestId !== logRequestId) return;
    state.commits = result.commits;
    state.logMs = result.ms;
    state.logHasMore = Boolean(result.hasMore);
    state.logNextCursor = result.nextCursor ?? '';
    state.logLoadingMore = false;
    state.logLoading = false;
    state.commitIndex = Math.min(state.commitIndex, Math.max(0, result.commits.length - 1));
    // Paint the commit list as soon as Log.list returns; loading the selected
    // commit's files/diff is a second round-trip and must not block history.
    if (state.tab === 'log') {
      renderLogArea();
      renderViewBar();
    }
    await loadCommitFiles();
  } catch (error) {
    if (token === repoLoad.token && requestId === logRequestId) {
      state.commits = [];
      state.logHasMore = false;
      state.logNextCursor = '';
      state.logLoadingMore = false;
      state.logLoading = false;
      state.commitFiles = [];
      report(error);
      if (state.tab === 'log') renderLogArea();
    }
  }
}

export async function loadMoreLog(): Promise<void> {
  const repo = selectedRepo();
  if (!repo || !state.logHasMore || !state.logNextCursor || state.logLoadingMore) return;
  const token = repoLoad.token;
  const requestId = logRequestId;
  state.logLoadingMore = true;
  refreshLogRowsOnly();
  try {
    const result = await api.log(repo.path, LOG_PAGE_SIZE, {
      branch: !state.branchAll && repo.branch ? repo.branch : undefined,
      all: state.branchAll,
      filterPath: state.fileFilter ?? undefined,
      cursor: state.logNextCursor,
      offset: state.commits.length,
      pickaxe: state.pickaxeQuery.trim() || undefined,
      pickaxeRegex: state.pickaxeRegex || undefined,
      author: state.authorFilter || undefined,
      since: timeFilterSince(),
      query: state.filterQuery.trim() || undefined,
    });
    if (token !== repoLoad.token || requestId !== logRequestId) return;
    const seen = new Set(state.commits.map((c) => c.hash));
    for (const commit of result.commits) {
      if (!seen.has(commit.hash)) state.commits.push(commit);
    }
    state.logHasMore = Boolean(result.hasMore);
    state.logNextCursor = result.nextCursor ?? '';
  } catch (error) {
    if (token === repoLoad.token && requestId === logRequestId) report(error);
  } finally {
    if (token === repoLoad.token && requestId === logRequestId) {
      state.logLoadingMore = false;
      renderLogArea();
    }
  }
}

export async function loadCommitFiles(): Promise<void> {
  const repo = selectedRepo();
  const commit = currentCommit();
  if (!repo || !commit) {
    state.commitFiles = [];
    state.filesHash = '';
    state.selectedFile = null;
    state.diff = null;
    return;
  }
  const token = repoLoad.token;
  const cacheKey = filesCacheKey(repo.path, commit.hash);
  const requestKey = `${cacheKey}\u0000${token}`;
  if (state.filesHash === commit.hash && state.commitFiles.length) {
    if (filesPendingStats(state.commitFiles)) {
      ensureCommitFileStats(repo.path, commit.hash, token, cacheKey, requestKey);
    }
    return;
  }
  const cached = commitFilesCache.get(cacheKey);
  if (cached) {
    state.commitFiles = cached;
    state.filesHash = commit.hash;
    state.selectedFile = cached[0] ?? null;
    state.diff = null;
    state.blame = null;
    if (filesPendingStats(cached)) {
      ensureCommitFileStats(repo.path, commit.hash, token, cacheKey, requestKey);
    }
    return;
  }
  state.busy = '读取文件列表…';
  renderViewBar();
  try {
    const files = await api.logFiles(repo.path, commit.hash, true);
    if (token !== repoLoad.token) return;
    commitFilesCache.set(cacheKey, files);
    if (commitFilesCache.size > 512) {
      const oldest = commitFilesCache.keys().next().value;
      if (oldest !== undefined) commitFilesCache.delete(oldest);
    }
    state.commitFiles = files;
    state.filesHash = commit.hash;
    state.selectedFile = files[0] ?? null;
    state.diff = null;
    state.blame = null;
    if (filesPendingStats(files)) {
      ensureCommitFileStats(repo.path, commit.hash, token, cacheKey, requestKey);
    }
  } catch (error) {
    report(error);
  } finally {
    if (token === repoLoad.token) {
      state.busy = null;
      render();
    }
  }
}

const IMAGE_EXT_RE = /\.(png|jpe?g|gif|webp|svg|ico|bmp)$/i;

export async function openCommitDiff(file: FileEntry): Promise<void> {
  const repo = selectedRepo();
  const commit = currentCommit();
  const compare = state.compare;
  if (!repo || (!commit && !compare)) return;
  const token = repoLoad.token;
  const request = ++diffRequest.value;
  const controller = nextDiffAbort();
  state.selectedFile = file;
  state.blame = null;
  state.imagePreview = null;
  const contextLines = state.expanded[diffKey('commit', changeKey(file))] ? 500 : 3;
  const revKey = compare ? `r:${compare.base.hash}..${compare.head.hash}` : `c:${commit!.hash}`;
  const cacheKey = diffCacheKey(repo.path, revKey, file, state.ignoreWhitespace, contextLines);
  const isImage = IMAGE_EXT_RE.test(file.path);
  const cachedDiff = isImage ? undefined : commitDiffCache.get(cacheKey);
  if (cachedDiff) {
    state.diff = cachedDiff;
    state.busy = null;
    if (state.tab === 'log') renderDetailsArea();
    if (state.fullDiff) renderFullDiffOnly();
    renderViewBar();
    return;
  }
  state.diff = null;
  state.busy = '读取 diff…';
  if (state.tab === 'log') renderDetailsArea();
  if (state.fullDiff) renderFullDiffOnly();
  try {
    const oldPath = file.oldPath ?? '';
    const result = compare
      ? await api.diffRange(
          repo.path,
          compare.base.hash,
          compare.head.hash,
          file.path,
          state.ignoreWhitespace,
          contextLines,
          controller.signal,
          oldPath,
        )
      : await api.diffCommit(
          repo.path,
          commit!.hash,
          file.path,
          state.ignoreWhitespace,
          contextLines,
          controller.signal,
          oldPath,
        );
    if (token !== repoLoad.token || request !== diffRequest.value) return;
    state.diff = await api.fullDiff(result.diff);
    if (!isImage) rememberDiff(cacheKey, state.diff);
    if ((state.diff.binary || IMAGE_EXT_RE.test(file.path)) && IMAGE_EXT_RE.test(file.path)) {
      const img = await api
        .diffImage(
          repo.path,
          file.path,
          compare ? { base: compare.base.hash, head: compare.head.hash } : { hash: commit!.hash },
        )
        .catch(() => null);
      if (token === repoLoad.token && request === diffRequest.value) {
        state.imagePreview = img;
      }
    }
  } catch (error) {
    if (isAbortError(error)) return;
    report(error);
    state.diff = null;
  } finally {
    if (token === repoLoad.token && request === diffRequest.value) {
      state.busy = null;
      if (state.tab === 'log') renderDetailsArea();
      if (state.fullDiff) renderFullDiffOnly();
      renderViewBar();
    }
  }
}

export async function loadChanges(): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  const token = repoLoad.token;
  try {
    const result = await api.changes(repo.path);
    if (token !== repoLoad.token) return;
    state.changes = result.files;
    state.opState = result.opState ?? '';
    if (result.rebaseInProgress !== undefined) {
      // Keep the Changes view and Log banner in sync with an in-progress
      // rebase without racing an extra IPC round-trip at render time.
      state.rebaseState = result.rebaseInProgress
        ? {
            inProgress: true,
            headName: '',
            msgNum: result.rebaseMsgNum ?? 0,
            end: result.rebaseEnd ?? 0,
            onto: '',
            conflicts: result.files.filter((file) => file.conflict).map((file) => file.path),
          }
        : null;
    }
    if (!state.changes.some((file) => changeKey(file) === state.selectedChangeKey)) {
      const first = state.changes.find((file) => file.group === 'unstaged') ?? state.changes[0] ?? null;
      state.selectedChangeKey = first ? changeKey(first) : '';
      state.changeDiff = null;
    }
    if (state.tab === 'changes' || (state.fullDiff && state.fullDiffSource === 'worktree')) {
      const selected = state.changes.find((file) => changeKey(file) === state.selectedChangeKey) ?? null;
      if (selected) await loadChangeDiff(selected);
      else state.changeDiff = null;
    }
  } catch (error) {
    report(error);
  }
}

export async function loadChangeDiff(file: FileEntry): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  const token = repoLoad.token;
  const request = ++diffRequest.value;
  const controller = nextDiffAbort();
  state.blame = null;
  state.changeDiff = null;
  state.selectedDiffLines = new Set();
  state.lastLineSelect = null;
  state.imagePreview = null;
  state.busy = '读取 diff…';
  if (state.tab === 'changes') renderChangesArea();
  if (state.fullDiff) renderFullDiffOnly();
  try {
    const result = await api.diffWorkdir(
      repo.path,
      file.path,
      file.group === 'staged',
      file.untracked === true,
      state.ignoreWhitespace,
      state.expanded[diffKey('workdir', changeKey(file))] ? 500 : 3,
      controller.signal,
    );
    if (token !== repoLoad.token || request !== diffRequest.value) return;
    state.changeDiff = await api.fullDiff(result.diff);
    if ((state.changeDiff.binary || IMAGE_EXT_RE.test(file.path)) && IMAGE_EXT_RE.test(file.path)) {
      const img = await api
        .diffImage(repo.path, file.path, {
          staged: file.group === 'staged',
          untracked: file.untracked === true,
        })
        .catch(() => null);
      if (token === repoLoad.token && request === diffRequest.value) {
        state.imagePreview = img;
      }
    }
  } catch (error) {
    if (isAbortError(error)) return;
    report(error);
    state.changeDiff = null;
  } finally {
    if (token === repoLoad.token && request === diffRequest.value) {
      state.busy = null;
      if (state.tab === 'changes') renderChangesArea();
      if (state.fullDiff) renderFullDiffOnly();
      renderViewBar();
    }
  }
}


export async function refreshStatus(paths?: string[]): Promise<void> {
  const targets = paths ?? state.repos.map((repo) => repo.path);
  if (!targets.length) return;
  try {
    const result = await api.status(targets);
    for (const repo of result.repos) updateRepo(repo);
    state.lastRefresh = Date.now();
    renderSidebarOnly();
    renderTopBarState();
    renderViewBar();
  } catch (error) {
    report(error);
  }
}

export async function refreshAfterWrite(reloadLog = true): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  clearCommitCaches();
  await refreshStatus([repo.path]);
  await loadChanges();
  if (reloadLog) {
    const keepHash = currentCommit()?.hash ?? '';
    // Keep roughly the same history depth after a write so a user who scrolled
    // deep does not get snapped back to the newest page.
    const reloadLimit = Math.min(200, Math.max(LOG_INITIAL_LIMIT, state.commits.length + 1));
    await loadLog(reloadLimit);
    const list = visibleCommitList();
    const found = list.findIndex((commit) => commit.hash === keepHash);
    state.commitIndex = found >= 0 ? found : 0;
    state.filesHash = '';
    await loadCommitFiles();
    const firstFile = state.commitFiles[0];
    if (firstFile) await openCommitDiff(firstFile);
  }
  void refreshRebaseState();
  render();
}


let rescanInFlight = false;

export async function rescan(): Promise<void> {
  if (!state.host) {
    toast('重新扫描失败：工作区尚未初始化', 'error');
    return;
  }
  if (rescanInFlight) {
    toast('正在重新扫描根目录，请稍候…');
    return;
  }
  const extraRoots = state.host.extraRoots ?? [];
  if (!state.host.root && !extraRoots.length) {
    state.repos = [];
    state.selectedPath = '';
    state.busy = null;
    render();
    toast('工作区为空：请先选择根目录或添加仓库');
    return;
  }
  const previous = state.selectedPath;
  rescanInFlight = true;
  const rescanBtn = document.getElementById('rescanBtn') as HTMLButtonElement | null;
  if (rescanBtn) {
    rescanBtn.disabled = true;
    rescanBtn.classList.add('busy');
  }
  state.busy = '正在扫描根目录…';
  renderViewBar();
  try {
    const scan = await api.scan({
      root: state.host.root,
      extraRoots,
      excludeGlobs: state.host.excludeGlobs,
      scanDepth: state.host.scanDepth,
    });
    clearCommitCaches();
    state.repos = mergeScanned(scan.repos);
    if (!state.selectedPath || !state.repos.some((repo) => repo.path === state.selectedPath)) {
      const preferred =
        state.repos.find((repo) => repo.id === state.host?.selectedRepoId) ??
        visibleRepos(state.repos, state.excluded, '')[0] ??
        null;
      state.selectedPath = preferred?.path ?? '';
    }
    const excludedCount = state.repos.filter((repo) => state.excluded.includes(repo.path)).length;
    const detail = excludedCount > 0 ? `，其中 ${excludedCount} 个已排除` : '';
    toast(`重新扫描完成：共 ${state.repos.length} 个仓库${detail}`, 'success');
    // Repo statuses paint into the sidebar as they arrive; selecting the repo
    // and reading LOG/diff must not wait for every repository's git status.
    rescanInFlight = false;
    state.busy = null;
    if (rescanBtn) {
      rescanBtn.disabled = false;
      rescanBtn.classList.remove('busy');
    }
    render();
    void refreshStatus(scan.repos.map((repo) => repo.path));
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    report(new Error(`重新扫描失败：${message}`));
    rescanInFlight = false;
    state.busy = null;
    if (rescanBtn) {
      rescanBtn.disabled = false;
      rescanBtn.classList.remove('busy');
    }
    render();
    return;
  }
  if (state.selectedPath) {
    if (state.selectedPath !== previous || !state.commits.length) {
      void selectRepo(state.selectedPath);
    } else {
      // An explicit rescan doubles as "refresh everything" for the current
      // repository, including history changes made outside Knit.
      void refreshAfterWrite(true);
    }
  }
}


// --- manually added roots ------------------------------------------------

export const normKey = (path: string): string => path.replace(/\\/g, '/').replace(/\/+$/, '').toLowerCase();
export const isSameOrUnder = (child: string, parent: string): boolean => {
  const c = normKey(child);
  const p = normKey(parent);
  return c === p || c.startsWith(`${p}/`);
};

export async function addExtraRoot(): Promise<void> {
  const host = state.host;
  if (!host) return;
  let picked = '';
  try {
    picked = await api.pickExtraRoot();
  } catch (error) {
    report(error);
    return;
  }
  if (!picked) return;
  const key = normKey(picked);
  if (host.root && normKey(host.root) === key) {
    toast('该目录已是工作区根目录');
    return;
  }
  const current = host.extraRoots ?? [];
  if (current.some((path) => normKey(path) === key)) {
    toast('该目录已添加');
    return;
  }
  try {
    const extraRoots = [...current, picked];
    const saved = await api.saveSettings({ extraRoots });
    if (!saved.ok) throw new Error(saved.error || '添加目录失败');
    const next = saved.state ?? { ...host, extraRoots };
    state.host = next;

    // Adding a repo that was previously excluded should make it visible again.
    const excluded = next.excludeRepos ?? [];
    const kept = excluded.filter((path) => !isSameOrUnder(path, picked));
    if (kept.length !== excluded.length) {
      const res = await api.setExclusions(next.excludeGlobs, kept).catch(() => null);
      if (res?.ok) {
        next.excludeRepos = kept;
        state.excluded = kept;
      }
    }

    await rescan();
    const added =
      state.repos.find((repo) => normKey(repo.path) === key) ??
      state.repos.find((repo) => normKey(repo.path).startsWith(`${key}/`));
    if (added) {
      await selectRepo(added.path);
      toast(`已添加仓库：${added.name}`, 'success');
    } else {
      toast(`已添加：${baseName(picked)}（未发现 Git 仓库）`);
    }
  } catch (error) {
    report(error);
  }
}

export async function removeExtraRoot(path: string): Promise<void> {
  const host = state.host;
  if (!host) return;
  const key = normKey(path);
  const extraRoots = (host.extraRoots ?? []).filter((root) => normKey(root) !== key);
  try {
    const saved = await api.saveSettings({ extraRoots });
    if (!saved.ok) throw new Error(saved.error || '移除目录失败');
    state.host = saved.state ?? { ...host, extraRoots };
    await rescan();
    toast('已移除附加目录', 'success');
  } catch (error) {
    report(error);
  }
}


// --- tabs & full-diff -----------------------------------------------------

export async function switchTab(tab: Tab): Promise<void> {
  if (state.fullDiff) state.fullDiff = false;
  closePopover();
  state.tab = tab;
  state.blame = null;
  if (tab === 'changes') {
    await loadChanges();
  } else if (tab === 'console') {
    try {
      const result = await api.console();
      state.console = result.commands;
    } catch (error) {
      report(error);
    }
  } else if (tab === 'shelf') {
    await loadShelf();
  } else if (tab === 'log') {
    if (!state.commitFiles.length) await loadCommitFiles();
    if (state.selectedFile && !state.diff) await openCommitDiff(state.selectedFile);
  }
  render();
}

export function openFullDiff(source: 'commit' | 'worktree'): void {
  const repo = selectedRepo();
  if (!repo) return;
  if (source === 'worktree') {
    if (!state.changes.length) {
      toast('当前工作区没有未提交的更改');
      return;
    }
    if (!state.selectedChangeKey) state.selectedChangeKey = changeKey(state.changes[0]);
    const file = state.changes.find((f) => changeKey(f) === state.selectedChangeKey);
    if (file && !state.changeDiff) void loadChangeDiff(file);
  } else {
    if (!state.commitFiles.length) {
      toast('当前提交没有可查看的变更');
      return;
    }
    if (!state.selectedFile) state.selectedFile = state.commitFiles[0];
    if (state.selectedFile && !state.diff) void openCommitDiff(state.selectedFile);
  }
  closePopover();
  state.fullDiff = true;
  state.fullDiffSource = source;
  renderFullDiffOnly();
}

export function closeFullDiff(): void {
  if (!state.fullDiff) return;
  state.fullDiff = false;
  render();
}

export async function stepDiffFile(delta: number): Promise<void> {
  const isWorktree = state.fullDiff ? state.fullDiffSource === 'worktree' : state.tab === 'changes';
  if (isWorktree) {
    if (!state.changes.length) return;
    let idx = state.changes.findIndex((f) => changeKey(f) === state.selectedChangeKey);
    if (idx < 0) idx = 0;
    idx = (idx + delta + state.changes.length) % state.changes.length;
    const next = state.changes[idx];
    if (!next) return;
    state.selectedChangeKey = changeKey(next);
    await loadChangeDiff(next);
  } else {
    if (!state.commitFiles.length) return;
    let idx = state.selectedFile ? state.commitFiles.findIndex((f) => f.path === state.selectedFile?.path) : 0;
    if (idx < 0) idx = 0;
    idx = (idx + delta + state.commitFiles.length) % state.commitFiles.length;
    const next = state.commitFiles[idx];
    if (!next) return;
    await openCommitDiff(next);
  }
}

/** Jump to the previous/next changed block inside the visible diff. */
export function stepDiffChange(delta: number): void {
  const container = Array.from(document.querySelectorAll<HTMLElement>('.diff-scroll')).find(
    (el) => el.offsetParent !== null && el.querySelector('[data-change]'),
  );
  if (!container) return;
  const changes = Array.from(container.querySelectorAll<HTMLElement>('[data-change]'));
  if (!changes.length) return;
  const rect = container.getBoundingClientRect();
  const tops = changes.map(
    (el) => el.getBoundingClientRect().top - rect.top + container.scrollTop,
  );
  const current = container.scrollTop;
  const saved = Number(container.dataset.changeCursor ?? '-1');
  const hasCursor = Number.isInteger(saved) && saved >= 0 && saved < changes.length;
  let idx: number;
  if (hasCursor) {
    idx = (saved + delta + changes.length) % changes.length;
  } else if (delta > 0) {
    idx = tops.findIndex((top) => top > current + 2);
    if (idx < 0) idx = 0;
  } else {
    idx = -1;
    for (let i = 0; i < tops.length; i += 1) {
      if (tops[i] < current - 2) idx = i;
    }
    if (idx < 0) idx = tops.length - 1;
  }
  container.dataset.changeCursor = String(idx);
  // Instant jump: deterministic and matches "next change" navigation; smooth
  // scrolling can still be animating when the user presses the key again.
  container.scrollTop = Math.max(0, tops[idx] - 6);
  container
    .querySelectorAll('.change-focus')
    .forEach((el) => el.classList.remove('change-focus'));
  changes[idx].classList.add('change-focus');
  window.setTimeout(() => changes[idx].classList.remove('change-focus'), 900);
}
