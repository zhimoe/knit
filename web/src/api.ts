// Typed wrappers over Nimi v0.6.8's IPC bridge (docs/03 §3).
//
// Background methods (`Repo.*`, `Log.*`, `Diff.*`, …) run on Nimi's GC-free
// worker pool, support AbortSignal cancellation via `window.nimi.stream`, and
// resolve with `{ok, data} | {ok, error}`. Host events arrive in real time via
// `window.nimi.on` without polling.

import type {
  BlameLine,
  ChangesResult,
  ChunkResult,
  CommitResult,
  ConsoleEntry,
  DiffFile,
  DiffResult,
  FileEntry,
  GitCommandEvent,
  GitRef,
  HostState,
  ImagePreview,
  LogResult,
  MergeState,
  RebaseCommit,
  RebaseState,
  ReflogEntry,
  RemoteInfo,
  Repo,
  RepoChangedEvent,
  ScanResult,
  ShelfItem,
  StatusResult,
  TermStartedEvent,
  TermDataEvent,
  TermExitEvent,
  WorktreeInfo,
} from './types';

import type { NimiBridge, StreamOptions } from './nimi-runtime';

export type { StreamOptions };

declare global {
  interface Window {
    knitEvent?: (name: string, payloadJson: string) => void;
  }
}

type Envelope<T> = { ok: true; data: T } | { ok: false; error: { kind: string; message: string; hint?: string } };

function bridge(): NimiBridge {
  const b = window.nimi ?? window.mygo;
  if (!b) throw new Error('nimi bridge 未注入（页面不在 nimi:// 下加载？）');
  return b;
}

export class IpcError extends Error {
  constructor(
    public kind: string,
    message: string,
  ) {
    super(message);
    this.name = 'IpcError';
  }
}

export function isAbortError(error: unknown): boolean {
  if (error instanceof DOMException && error.name === 'AbortError') return true;
  if (error instanceof IpcError && error.kind === 'cancelled') return true;
  if (error instanceof Error && /cancelled|aborted/i.test(error.message)) return true;
  return false;
}

async function callEnvelope<T>(method: string, args: unknown, signal?: AbortSignal): Promise<T> {
  const b = bridge();
  const wireArg = JSON.stringify(args);
  const raw =
    signal && typeof b.stream === 'function'
      ? await b.stream(method, { args: [wireArg], signal })
      : await b.call(method, wireArg);
  if (typeof raw !== 'object' || raw === null) throw new Error(`${method}: 返回值不是对象`);
  const envelope = raw as Envelope<T>;
  if (!('ok' in envelope)) throw new Error(`${method}: 缺少 ok 字段`);
  if (envelope.ok === false) {
    const { message, hint } = envelope.error;
    throw new IpcError(envelope.error.kind, hint ? `${message}（${hint}）` : message);
  }
  return envelope.data;
}

async function guard<T>(label: string, run: () => Promise<T>): Promise<T> {
  try {
    return await run();
  } catch (error) {
    if (isAbortError(error)) {
      throw new IpcError('cancelled', `${label} 已取消`);
    }
    if (error instanceof IpcError) throw error;
    throw new IpcError('internal', `${label} 失败：${error instanceof Error ? error.message : String(error)}`);
  }
}

const call = <T>(method: string, args: unknown, signal?: AbortSignal): Promise<T> =>
  guard(method, () => callEnvelope<T>(method, args, signal));

export const api = {
  version: () => guard('Shell.version', () => bridge().call('Shell.version') as Promise<string>),

  bootFailed: () => guard('Shell.bootFailed', () => bridge().call('Shell.bootFailed')),
  ready: (repos: number, ms: number) => guard('Shell.ready', () => bridge().call('Shell.ready', repos, ms)),

  hostState: () =>
    guard('Shell.getState', async () => {
      const raw = await bridge().call('Shell.getState');
      return JSON.parse(String(raw)) as HostState;
    }),

  setRoot: (path: string) =>
    guard('Shell.setRoot', async () => JSON.parse(String(await bridge().call('Shell.setRoot', path))) as { ok: boolean; root: string }),

  setSelected: (repoId: string) =>
    guard('Shell.setSelected', async () => {
      const raw = await bridge().call('Shell.setSelected', repoId);
      return JSON.parse(String(raw)) as { ok: boolean };
    }),

  setExclusions: (globs: string[], repos: string[]) =>
    guard('Shell.setExclusions', async () => {
      const raw = await bridge().call('Shell.setExclusions', JSON.stringify({ globs, repos }));
      return JSON.parse(String(raw)) as { ok: boolean; error?: string };
    }),

  pickRoot: () => guard('Shell.pickRoot', () => bridge().call('Shell.pickRoot') as Promise<string>),

  pickExtraRoot: () => guard('Shell.pickExtraRoot', () => bridge().call('Shell.pickExtraRoot') as Promise<string>),

  pickPatch: () => guard('Shell.pickPatch', () => bridge().call('Shell.pickPatch') as Promise<string>),

  setTheme: (dark: boolean) =>
    bridge()
      .call('Shell.setTheme', dark)
      .catch(() => ({ ok: false })),

  openFile: (path: string, line = 0) =>
    guard('Shell.openFile', async () => {
      const raw = await bridge().call('Shell.openFile', path, line);
      const parsed = JSON.parse(String(raw)) as { ok: boolean; error?: string };
      if (!parsed.ok) throw new IpcError('internal', parsed.error || '打开文件失败');
      return parsed;
    }),

  revealPath: (path: string) =>
    guard('Shell.revealPath', async () => {
      const raw = await bridge().call('Shell.revealPath', path);
      const parsed = JSON.parse(String(raw)) as { ok: boolean; error?: string };
      if (!parsed.ok) throw new IpcError('internal', parsed.error || '打开文件所在目录失败');
      return parsed;
    }),

  saveSettings: (settings: Partial<HostState>) =>
    guard('Shell.saveSettings', async () => {
      const raw = await bridge().call('Shell.saveSettings', JSON.stringify(settings));
      return JSON.parse(String(raw)) as { ok: boolean; state?: HostState; error?: string };
    }),

  jsError: (message: string) => {
    window.setTimeout(() => {
      try {
        const b = bridge();
        if (typeof b.reportError === 'function') {
          b.reportError(message);
        } else {
          void b.call('Shell.jsError', message).catch(() => undefined);
        }
      } catch {
        /* the bridge can be gone during shutdown */
      }
    }, 0);
  },

  scan: (args: { root: string; extraRoots?: string[]; excludeGlobs: string[]; scanDepth: number }) =>
    call<ScanResult>('Repo.scan', args),

  status: (paths: string[], signal?: AbortSignal) => call<StatusResult>('Repo.status', { paths }, signal),

  cached: (root: string) => call<Repo[]>('Repo.cached', { root }),

  changes: (path: string) => call<ChangesResult>('Repo.changes', { path }),

  log: (
    path: string,
    limit = 200,
    opts: {
      branch?: string;
      all?: boolean;
      filterPath?: string;
      cursor?: string;
      offset?: number;
      pickaxe?: string;
      pickaxeRegex?: boolean;
      author?: string;
      since?: string;
      query?: string;
    } = {},
  ) => call<LogResult>('Log.list', { path, limit, ...opts }),

  logFiles: (path: string, hash: string, light = false) =>
    call<FileEntry[]>('Log.files', light ? { path, hash, light: true } : { path, hash }),

  logFileStats: (path: string, hash: string) => call<FileEntry[]>('Log.fileStats', { path, hash }),

  logRefs: (path: string) => call<{ refs: GitRef[] }>('Log.refs', { path }),

  compareFiles: (path: string, base: string, head: string) =>
    call<FileEntry[]>('Log.compareFiles', { path, base, head }),

  reflog: (path: string, limit = 80) => call<{ entries: ReflogEntry[] }>('Log.reflog', { path, limit }),

  diffCommit: (
    path: string,
    hash: string,
    file: string,
    ignoreWhitespace = false,
    contextLines = 3,
    signal?: AbortSignal,
    oldPath = '',
  ) =>
    call<DiffResult>(
      'Diff.commit',
      { path, hash, file, ignoreWhitespace, contextLines, ...(oldPath ? { oldPath } : {}) },
      signal,
    ),

  diffRange: (
    path: string,
    base: string,
    head: string,
    file: string,
    ignoreWhitespace = false,
    contextLines = 3,
    signal?: AbortSignal,
    oldPath = '',
  ) =>
    call<DiffResult>(
      'Diff.range',
      { path, base, head, file, ignoreWhitespace, contextLines, ...(oldPath ? { oldPath } : {}) },
      signal,
    ),

  diffImage: (
    path: string,
    file: string,
    opts: { hash?: string; staged?: boolean; untracked?: boolean; base?: string; head?: string } = {},
  ) => call<ImagePreview>('Diff.image', { path, file, ...opts }),

  diffWorkdir: (
    path: string,
    file: string,
    staged: boolean,
    untracked: boolean,
    ignoreWhitespace = false,
    contextLines = 3,
    signal?: AbortSignal,
  ) => call<DiffResult>('Diff.workdir', { path, file, staged, untracked, ignoreWhitespace, contextLines }, signal),

  diffChunk: (token: string, index: number) => call<ChunkResult>('Diff.chunk', { token, index }),

  stageHunk: (path: string, patch: string, reverse = false) =>
    call<{ ok: boolean }>('Stage.hunk', { path, patch, reverse }),

  discardHunk: (path: string, patch: string) =>
    call<{ ok: boolean }>('Stage.discardHunk', { path, patch }),

  stageFiles: (path: string, files: string[], staged: boolean) =>
    call<{ ok: boolean }>('Stage.files', { path, files, staged }),

  discard: (path: string, files: string[], directDeletes: string[]) =>
    call<{ ok: boolean }>('Stage.discard', { path, files, directDeletes }),

  commit: (path: string, message: string, amend: boolean, push: boolean, noVerify = false) =>
    call<CommitResult>('Commit.create', { path, message, amend, push, noVerify }),

  getIdentity: (path: string) => call<{ name: string; email: string }>('Repo.getIdentity', { path }),

  setIdentity: (path: string, name: string, email: string, global = false) =>
    call<{ ok: boolean }>('Repo.setIdentity', { path, name, email, global }),

  cherryPick: (path: string, hash: string) => call<{ ok: boolean }>('Commit.cherryPick', { path, hash }),

  cherryPickMany: (path: string, hashes: string[]) => call<{ ok: boolean }>('Commit.cherryPick', { path, hashes }),

  revert: (path: string, hash: string) => call<{ ok: boolean }>('Commit.revert', { path, hash }),

  createPatch: (path: string, hash: string) => call<{ ok: boolean; file: string }>('Commit.patch', { path, hash }),

  resetRepo: (path: string, rev: string, mode: 'soft' | 'mixed' | 'hard') =>
    call<{ ok: boolean }>('Repo.reset', { path, rev, mode }),

  repoClone: (url: string, parentDir = '', folderName = '') =>
    call<{ ok: boolean; path: string }>('Repo.clone', { url, parentDir, folderName }),

  repoInit: (dir: string, name = '', branch = 'main') =>
    call<{ ok: boolean; path: string }>('Repo.init', { dir, name, branch }),

  addGitignore: (path: string, pattern: string) =>
    call<{ ok: boolean }>('Repo.addGitignore', { path, pattern }),

  pushForce: (path: string) => call<{ ok: boolean }>('Commit.pushForce', { path }),

  mergeState: (path: string, file: string) => call<MergeState>('Merge.state', { path, file }),

  mergeResolve: (path: string, file: string, resolved: string) =>
    call<{ ok: boolean }>('Merge.resolve', { path, file, resolved }),

  mergeResolveSide: (path: string, file: string, side: 'ours' | 'theirs') =>
    call<{ ok: boolean }>('Merge.resolveSide', { path, file, side }),

  shelfList: (path: string) => call<ShelfItem[]>('Shelf.list', { path }),

  shelfSave: (path: string) => call<{ ok: boolean; file: string }>('Shelf.save', { path }),

  shelfStashPush: (path: string, message = '') =>
    call<{ ok: boolean; message: string }>('Shelf.stashPush', { path, message }),

  shelfApply: (path: string, id: string, pop = false) =>
    call<{ ok: boolean }>('Shelf.apply', { path, id, pop }),

  shelfDrop: (path: string, id: string) => call<{ ok: boolean }>('Shelf.drop', { path, id }),

  shelfStat: (path: string, id: string) => call<{ text: string }>('Shelf.stat', { path, id }),

  shelfImport: (path: string, source: string) => call<{ file: string }>('Shelf.import', { path, source }),

  console: () => call<{ commands: ConsoleEntry[] }>('Git.console', {}),

  /** Spawns the shell and returns immediately; output arrives via events. */
  termStart: (args: { path: string; sessionId: string; cols: number; rows: number }) =>
    call<{ sessionId: string; code: number }>('Term.start', args),

  /** `data` is base64-encoded raw keyboard bytes. */
  termWrite: (sessionId: string, data: string) =>
    call<{ ok: boolean }>('Term.write', { sessionId, data }),

  termResize: (sessionId: string, cols: number, rows: number) =>
    call<{ ok: boolean }>('Term.resize', { sessionId, cols, rows }),

  termStop: (sessionId: string) => call<{ ok: boolean }>('Term.stop', { sessionId }),

  openTemp: (path: string, hash: string, file: string) =>
    call<{ path: string }>('External.openTemp', { path, hash, file }),

  worktreeList: (path: string) => call<{ worktrees: WorktreeInfo[] }>('Worktree.list', { path }),

  worktreeAdd: (path: string, branch: string, startPoint = 'HEAD', dir = '') =>
    call<{ ok: boolean; path: string; branch: string; handId: string }>('Worktree.add', {
      path,
      branch,
      startPoint,
      dir,
    }),

  worktreeRemove: (path: string, worktreePath: string) =>
    call<{ ok: boolean }>('Worktree.remove', { path, worktreePath }),

  worktreePrune: (path: string) => call<{ ok: boolean }>('Worktree.prune', { path }),

  blame: (path: string, file: string, hash = '', minLine = 1, limit = 2000) =>
    call<{ lines: BlameLine[]; minLine: number; nextLine: number; hasMore: boolean; ms: number }>('Blame.file', {
      path,
      file,
      hash,
      minLine,
      limit,
    }),

  branchFetch: (path: string) => call<{ ok: boolean }>('Branch.fetch', { path }),

  branchPull: (path: string, rebase = false) =>
    call<{ ok: boolean; conflict: boolean; conflicts?: string[]; output?: string }>('Branch.pull', {
      path,
      rebase,
    }),

  branchPush: (path: string, includeTags = false) =>
    call<{ ok: boolean }>('Branch.push', { path, includeTags }),

  tagCreate: (path: string, name: string, target = 'HEAD', message = '') =>
    call<{ ok: boolean }>('Tag.create', { path, name, target, message }),

  tagDelete: (path: string, name: string, deleteRemote = false) =>
    call<{ ok: boolean }>('Tag.delete', { path, name, deleteRemote }),

  tagPush: (path: string, name: string) => call<{ ok: boolean }>('Tag.push', { path, name }),

  remoteList: (path: string) => call<{ remotes: RemoteInfo[] }>('Remote.list', { path }),

  remoteAdd: (path: string, name: string, url: string) =>
    call<{ ok: boolean }>('Remote.add', { path, name, url }),

  remoteSetUrl: (path: string, name: string, url: string) =>
    call<{ ok: boolean }>('Remote.setUrl', { path, name, url }),

  remoteRemove: (path: string, name: string) => call<{ ok: boolean }>('Remote.remove', { path, name }),

  branchCheckout: (path: string, target: string) =>
    call<{ ok: boolean }>('Branch.checkout', { path, target }),

  branchCreate: (path: string, name: string, startPoint = 'HEAD', checkout = true) =>
    call<{ ok: boolean }>('Branch.create', { path, name, startPoint, checkout }),

  branchDelete: (path: string, name: string, force = false) =>
    call<{ ok: boolean }>('Branch.delete', { path, name, force }),

  branchMerge: (path: string, branch: string) =>
    call<{ ok: boolean; conflict: boolean; conflicts?: string[]; output?: string }>('Branch.merge', {
      path,
      branch,
    }),

  branchMergeAbort: (path: string) => call<{ ok: boolean }>('Branch.mergeAbort', { path }),

  branchRename: (path: string, oldName: string, newName: string) =>
    call<{ ok: boolean }>('Branch.rename', { path, oldName, newName }),

  branchDeleteRemote: (path: string, remoteRef: string) =>
    call<{ ok: boolean }>('Branch.deleteRemote', { path, remoteRef }),

  branchRebase: (path: string, onto: string) =>
    call<{ ok: boolean; conflict: boolean; conflicts?: string[]; output?: string }>('Branch.rebase', {
      path,
      onto,
    }),

  branchOpAction: (path: string, op: 'merge' | 'cherry-pick' | 'revert', action: 'continue' | 'abort' | 'skip') =>
    call<{ ok: boolean; conflict: boolean; conflicts?: string[] }>('Branch.opAction', { path, op, action }),

  rebasePlan: (path: string, onto: string) =>
    call<{ commits: RebaseCommit[]; onto: string }>('Rebase.plan', { path, onto }),

  rebaseState: (path: string) => call<RebaseState>('Rebase.state', { path }),

  rebaseStart: (path: string, onto: string, todo: RebaseCommit[]) =>
    call<{ ok: boolean; conflict: boolean; state: RebaseState }>('Rebase.start', { path, onto, todo }),

  rebaseAction: (path: string, op: 'continue' | 'abort' | 'skip') =>
    call<{ ok: boolean; conflict: boolean; state: RebaseState }>('Rebase.action', { path, op }),

  /** Load every chunk of a truncated diff. */
  async fullDiff(diff: DiffFile): Promise<DiffFile> {
    if (!diff.truncated || !diff.token) return diff;
    if (diff.hunks.length > 0) return diff;
    // Fast path via Nimi v0.6.8 mounted `/blobs` VFS when available; fall back to `Diff.chunk`.
    try {
      const resp = await fetch(`/blobs/${diff.token}.json`);
      if (resp.ok) {
        return (await resp.json()) as DiffFile;
      }
    } catch {
      /* fallback to chunk RPC in offline harness or older schemes */
    }
    let text = '';
    const count = diff.chunks ?? 0;
    for (let index = 0; index < count; index += 1) {
      const part = await api.diffChunk(diff.token, index);
      text += part.chunk;
    }
    return JSON.parse(text) as DiffFile;
  },
};

// --- events ---------------------------------------------------------------

const EVENT_NAMES = [
  'repo:changed',
  'git:command',
  'term:started',
  'term:data',
  'term:exit',
] as const;

type EventName = (typeof EVENT_NAMES)[number];
type Handler = (payload: unknown) => void;
const handlers = new Map<EventName, Set<Handler>>();
let bridgeInstalled = false;

export function onEvent(name: EventName, handler: Handler): void {
  let set = handlers.get(name);
  if (!set) {
    set = new Set();
    handlers.set(name, set);
  }
  set.add(handler);
}

function dispatchHostEvent(name: EventName, rawPayload: unknown): void {
  const set = handlers.get(name);
  if (!set || set.size === 0) return;
  let payload: unknown = rawPayload;
  if (typeof rawPayload === 'string') {
    try {
      payload = JSON.parse(rawPayload);
    } catch {
      payload = rawPayload;
    }
  }
  for (const handler of set) {
    try {
      handler(payload);
    } catch (error) {
      console.error('knit event handler failed', name, error);
    }
  }
}

export function installEventBridge(): void {
  if (bridgeInstalled) return;
  bridgeInstalled = true;
  // Subscribe to Nimi v0.6.8 native host -> page push events (`window.nimi.on`).
  try {
    const b = window.nimi ?? window.mygo;
    if (b && typeof b.on === 'function') {
      for (const name of EVENT_NAMES) {
        b.on(name, (payload) => dispatchHostEvent(name, payload));
      }
    }
  } catch {
    /* ignore in pure unit environments without window.nimi */
  }
  // Keep `window.knitEvent` compatibility for offline UI test harness (`web/test/harness.html`).
  window.knitEvent = (name: string, payloadJson: string) => {
    dispatchHostEvent(name as EventName, payloadJson);
  };
}

export type { TermStartedEvent, TermDataEvent, TermExitEvent, GitCommandEvent, RepoChangedEvent };
