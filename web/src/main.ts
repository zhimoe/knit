// Knit frontend entry point.
//
// Boot flow: Shell.getState → Repo.cached (instant paint + Shell.ready)
// → Repo.scan → Repo.status → Log.list + Log.files + Repo.changes.

import { api } from './api';
import type { Repo } from './types';
import { mountShell } from './shell';
import { icon } from './views/icons';
import { visibleRepos } from './views/sidebar';
import { esc } from './views/util';
import { mergeScanned, state } from './state';
import { initTheme, toast } from './ui-feedback';
import { bindSplitters, restoreSplitterSizes } from './splitters';
import { render, report } from './render';
import { loadChanges, refreshStatus, selectRepo, switchTab } from './controllers/loader';
import { openMerge } from './controllers/stage-merge';
import { openBranchModal } from './controllers/branch-remote';
import { installHostEvents } from './controllers/terminal';
import { bindEvents } from './controllers/events';

async function boot(): Promise<void> {
  const started = performance.now();
  let readySent = false;
  const signalReady = async (): Promise<void> => {
    if (readySent) return;
    readySent = true;
    await api.ready(state.repos.length, Math.round(performance.now() - started));
  };

  try {
    state.host = await api.hostState();
    state.excluded = [...state.host.excludeRepos];
    state.diffMode = state.host.diffMode ?? 'split';
    if (state.host.gitAvailable === false) {
      toast('未检测到 Git，请安装 Git for Windows 并确保 git 在 PATH 中', 'error');
    }
    const extraRoots = state.host.extraRoots ?? [];
    if (!state.host.root && !extraRoots.length) {
      state.repos = [];
      state.selectedPath = '';
      render();
      await signalReady();
      return;
    }

    // Start scanning immediately and overlap it with the cached-index read.
    // Attach a handler right away so an early rejection is not reported as an
    // unhandled rejection before the later await.
    const scanPromise = api
      .scan({
        root: state.host.root,
        extraRoots,
        excludeGlobs: state.host.excludeGlobs,
        scanDepth: state.host.scanDepth,
      })
      .then(
        (scan) => ({ ok: true as const, scan }),
        (error) => ({ ok: false as const, error }),
      );
    let cached: Repo[] = [];
    try {
      cached = await api.cached(state.host.root);
    } catch {
      cached = [];
    }
    state.repos = cached;
    const pickPreferred = (): Repo | null =>
      state.repos.find((repo) => repo.id === state.host?.selectedRepoId) ??
      visibleRepos(state.repos, state.excluded, '')[0] ??
      null;
    state.selectedPath = pickPreferred()?.path ?? '';
    render();
    if (cached.length && !state.host.smoke) await signalReady();
    if (state.selectedPath) void selectRepo(state.selectedPath);

    const scanResult = await scanPromise;
    if (!scanResult.ok) throw scanResult.error;
    const scan = scanResult.scan;
    state.repos = mergeScanned(scan.repos);
    state.lastRefresh = Date.now();
    const stillValid = state.repos.some((repo) => repo.path === state.selectedPath);
    if (!stillValid) {
      state.selectedPath = pickPreferred()?.path ?? '';
      render();
      if (state.selectedPath) void selectRepo(state.selectedPath);
    } else {
      render();
      if (!cached.length && state.selectedPath) void selectRepo(state.selectedPath);
    }
    if (!readySent) {
      render();
      await signalReady();
    }

    const statusPaths = state.repos.map((repo) => repo.path);
    if (state.selectedPath) {
      const idx = statusPaths.indexOf(state.selectedPath);
      if (idx > 0) {
        statusPaths.splice(idx, 1);
        statusPaths.unshift(state.selectedPath);
      }
    }
    void refreshStatus(statusPaths);

    const hash = location.hash.replace('#', '');
    if (hash === 'changes') await switchTab('changes');
    if (hash === 'merge') {
      await loadChanges();
      const conflict = state.changes.find((file) => file.conflict) ?? null;
      if (conflict) await openMerge(conflict.path);
    }
    if (hash === 'branches') {
      await openBranchModal();
    }
  } catch (error) {
    report(error);
    const list = document.getElementById('repoList');
    if (list) {
      list.innerHTML = `<div class="repo-list-empty">${icon('x')}<div>启动失败：${esc(
        error instanceof Error ? error.message : String(error),
      )}</div></div>`;
    }
    await api.bootFailed();
  }
}

window.addEventListener('error', (event) => {
  api.jsError(`uncaught: ${event.message} (${event.filename}:${event.lineno})`);
});
window.addEventListener('unhandledrejection', (event) => {
  api.jsError(`unhandledrejection: ${String(event.reason)}`);
});

mountShell();
initTheme();
restoreSplitterSizes();
installHostEvents();
bindSplitters();
bindEvents();
void boot();
