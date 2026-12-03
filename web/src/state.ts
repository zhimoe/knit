// Centralised application state, localStorage helpers, and pure state selectors.

import type {
  AgentConfig,
  BlameLine,
  Commit,
  CompareSelection,
  ConsoleEntry,
  DiffFile,
  FileEntry,
  GitRef,
  HostState,
  ImagePreview,
  MergeState,
  Mode,
  RebaseCommit,
  RebaseState,
  ReflogEntry,
  RemoteInfo,
  Repo,
  RepoOpState,
  ShelfItem,
  Tab,
  WorktreeInfo,
} from './types';
import type { AgentLine } from './views/agent';
import type { BranchModalTab } from './views/branch';
import type { LogFilterState } from './views/log';
import type { MergeChoice, MergeSegment } from './views/merge';
import { changeKey } from './views/util';

// --- types & state --------------------------------------------------------

export interface MergeView {
  file: string;
  state: MergeState;
  segments: MergeSegment[];
  choices: MergeChoice[];
  active: number;
  editMode: boolean;
  customText: string | null;
  syncScroll: boolean;
}

export interface BranchView {
  tab: BranchModalTab;
  refs: GitRef[];
  remotes: RemoteInfo[];
  busy: boolean;
  filter: string;
  editingRemote: string | null;
  editingBranch: string | null;
}

export interface ReflogView {
  entries: ReflogEntry[];
  loading: boolean;
  busy: boolean;
}

export interface RepoModalView {
  tab: 'clone' | 'init';
  busy: boolean;
}

export interface RebaseView {
  onto: string;
  items: RebaseCommit[];
  busy: boolean;
}

export interface WorktreeView {
  items: WorktreeInfo[];
  busy: boolean;
}

export interface BlameView {
  path: string;
  rev: string;
  lines: BlameLine[];
  nextLine: number;
  hasMore: boolean;
  loading: boolean;
  ms: number;
}

export interface DiscardModalState {
  targets: FileEntry[];
}

export interface ConfirmState {
  title: string;
  message: string;
  danger?: boolean;
  resolve: (ok: boolean) => void;
}

export type ActiveModal =
  | { kind: 'merge' }
  | { kind: 'branch' }
  | { kind: 'rebase' }
  | { kind: 'worktree' }
  | { kind: 'root' }
  | { kind: 'settings'; saving: boolean }
  | { kind: 'reflog' }
  | { kind: 'repo' }
  | { kind: 'identity'; data: { name: string; email: string; push: boolean; saving: boolean } }
  | { kind: 'discard'; data: DiscardModalState }
  | { kind: 'confirm'; data: ConfirmState }
  | null;

export type RepoFilter = 'all' | 'dirty' | 'sync' | 'conflict';
export type RepoSort = 'name' | 'recent' | 'dirty';

export interface AppState {
  host: HostState | null;
  repos: Repo[];
  excluded: string[];
  excludedOpen: boolean;
  sidebarCollapsed: boolean;
  query: string;
  repoFilter: RepoFilter;
  repoSort: RepoSort;
  fetchAllBusy: boolean;
  selectedPath: string;
  tab: Tab;
  fullDiff: boolean;
  fullDiffSource: 'commit' | 'worktree';
  commits: Commit[];
  logMs: number;
  logHasMore: boolean;
  logNextCursor: string;
  logLoadingMore: boolean;
  logScrollTop: number;
  commitIndex: number;
  commitFiles: FileEntry[];
  filesHash: string;
  selectedFile: FileEntry | null;
  detailCollapsed: Set<string>;
  worktreeCollapsed: Set<string>;
  fileFilter: string | null;
  filterQuery: string;
  pickaxeQuery: string;
  pickaxeRegex: boolean;
  authorFilter: string;
  timeFilter: 'all' | 'today' | 'week' | 'month';
  branchAll: boolean;
  selectedHashes: Set<string>;
  compare: CompareSelection | null;
  diff: DiffFile | null;
  diffMode: 'split' | 'unified';
  ignoreWhitespace: boolean;
  expanded: Record<string, boolean>;
  renderAll: Record<string, boolean>;
  changes: FileEntry[];
  opState: RepoOpState;
  selectedChangeKey: string;
  changeDiff: DiffFile | null;
  selectedDiffLines: Set<string>;
  lastLineSelect: { hunk: number; row: number } | null;
  imagePreview: ImagePreview | null;
  imageMode: 'side' | 'slider';
  imageSlider: number;
  msg: string;
  amend: boolean;
  noVerify: boolean;
  draft: { text: string; ts: number } | null;
  busy: string | null;
  remoteBusy: 'fetch' | 'pull' | 'push' | null;
  lastRefresh: number;
  console: ConsoleEntry[];
  shelf: ShelfItem[];
  merge: MergeView | null;
  branchModal: BranchView | null;
  reflog: ReflogView | null;
  repoModal: RepoModalView | null;
  rebase: RebaseView | null;
  rebaseState: RebaseState | null;
  worktree: WorktreeView | null;
  blame: BlameView | null;
  modal: ActiveModal;
  popover: { key: string; anchor: HTMLElement; data?: string } | null;
  termOpen: boolean;
  termTab: string;
  mode: Mode;
  skills: Record<string, boolean>;
  config: AgentConfig | null;
  agentLines: AgentLine[];
  agentSession: string | null;
  agentRunning: boolean;
  agentBusy: boolean;
  agentQueuedPos: number;
  agentDirtyRecovery: { path: string; snapshotSha: string; preUntracked: string[] } | null;
  agentOneShot: 'commit' | null;
  agentOutputRaw: string;
  agentDirtyBefore: number;
  msgAtAgentStart: string;
  termSession: string | null;
  pendingWrites: string[];
}

export const DEFAULT_GLOBS = ['node_modules', 'target', '.venv', 'vendor', 'dist', 'build', '.cache'];

export const lsGet = (key: string): string | null => {
  try {
    return window.localStorage.getItem(key);
  } catch {
    return null;
  }
};

export const lsSet = (key: string, val: string): void => {
  try {
    window.localStorage.setItem(key, val);
  } catch {
    /* ignore storage quota errors */
  }
};

export const lsDel = (key: string): void => {
  try {
    window.localStorage.removeItem(key);
  } catch {
    /* ignore */
  }
};

export const state: AppState = {
  host: null,
  repos: [],
  excluded: [],
  excludedOpen: false,
  sidebarCollapsed: lsGet('knit.sidebar.collapsed') === '1',
  query: '',
  repoFilter: 'all',
  repoSort: (lsGet('knit.repoSort') as RepoSort | null) ?? 'name',
  fetchAllBusy: false,
  selectedPath: '',
  tab: 'log',
  fullDiff: false,
  fullDiffSource: 'commit',
  commits: [],
  logMs: 0,
  logHasMore: false,
  logNextCursor: '',
  logLoadingMore: false,
  logScrollTop: 0,
  commitIndex: 0,
  commitFiles: [],
  filesHash: '',
  selectedFile: null,
  detailCollapsed: new Set(),
  worktreeCollapsed: new Set(),
  fileFilter: null,
  filterQuery: '',
  pickaxeQuery: '',
  pickaxeRegex: false,
  authorFilter: '',
  timeFilter: 'all',
  branchAll: false,
  selectedHashes: new Set(),
  compare: null,
  diff: null,
  diffMode: 'split',
  ignoreWhitespace: false,
  expanded: {},
  renderAll: {},
  changes: [],
  opState: '',
  selectedChangeKey: '',
  changeDiff: null,
  selectedDiffLines: new Set(),
  lastLineSelect: null,
  imagePreview: null,
  imageMode: 'side',
  imageSlider: 50,
  msg: '',
  amend: false,
  noVerify: false,
  draft: null,
  busy: null,
  remoteBusy: null,
  lastRefresh: 0,
  console: [],
  shelf: [],
  merge: null,
  branchModal: null,
  reflog: null,
  repoModal: null,
  rebase: null,
  rebaseState: null,
  worktree: null,
  blame: null,
  modal: null,
  popover: null,
  termOpen: false,
  termTab: 'pi',
  mode: 'read',
  skills: { 'understanding-anything': true, 'commit-msg': true },
  config: null,
  agentLines: [],
  agentSession: null,
  agentRunning: false,
  agentBusy: false,
  agentQueuedPos: 0,
  agentDirtyRecovery: null,
  agentOneShot: null,
  agentOutputRaw: '',
  agentDirtyBefore: 0,
  msgAtAgentStart: '',
  termSession: null,
  pendingWrites: [],
};

export const diffRequest = { value: 0 };
let diffAbort: AbortController | null = null;
export function nextDiffAbort(): AbortController {
  diffAbort?.abort();
  diffAbort = new AbortController();
  return diffAbort;
}
export const repoLoad = { token: 0 };
export const watchRefreshed = new Map<string, number>();


export const $ = <T extends HTMLElement = HTMLElement>(selector: string): T => {
  const node = document.querySelector<T>(selector);
  if (!node) throw new Error(`缺少 DOM 节点 ${selector}`);
  return node;
};


export const selectedRepo = (): Repo | null => state.repos.find((repo) => repo.path === state.selectedPath) ?? null;

export function visibleCommitList(): Commit[] {
  const now = Date.now();
  const cutoff =
    state.timeFilter === 'today'
      ? now - 86_400_000
      : state.timeFilter === 'week'
        ? now - 7 * 86_400_000
        : state.timeFilter === 'month'
          ? now - 30 * 86_400_000
          : 0;
  const query = state.filterQuery.trim().toLowerCase();
  return state.commits.filter((commit) => {
    if (state.authorFilter && commit.author.name !== state.authorFilter) return false;
    if (cutoff && commit.committedAt < cutoff) return false;
    if (!query) return true;
    return `${commit.subject} ${commit.hash} ${commit.author.name}`.toLowerCase().includes(query);
  });
}

export function currentCommitIndex(): number {
  return Math.min(Math.max(0, state.commitIndex), Math.max(0, visibleCommitList().length - 1));
}

export function currentCommit(): Commit | null {
  const list = visibleCommitList();
  if (!list.length) return null;
  return list[currentCommitIndex()] ?? null;
}

export const diffKey = (kind: string, file: string): string => `${kind}:${file}`;

export function showAllRows(kind: 'commit' | 'workdir'): boolean {
  const file =
    kind === 'commit'
      ? state.selectedFile
      : state.changes.find((f) => changeKey(f) === state.selectedChangeKey) ?? null;
  if (!file) return false;
  return Boolean(state.renderAll[diffKey(kind, changeKey(file))]);
}

export function isExpanded(kind: 'commit' | 'workdir'): boolean {
  const file =
    kind === 'commit'
      ? state.selectedFile
      : state.changes.find((f) => changeKey(f) === state.selectedChangeKey) ?? null;
  if (!file) return false;
  return Boolean(state.expanded[diffKey(kind, changeKey(file))]);
}


export function currentLogFilter(commits: Commit[]): LogFilterState {
  const conflictCount = state.changes.filter((f) => f.conflict).length;
  return {
    branchAll: state.branchAll,
    filterPath: state.fileFilter,
    author: state.authorFilter,
    time: state.timeFilter,
    query: state.filterQuery,
    pickaxe: state.pickaxeQuery,
    pickaxeRegex: state.pickaxeRegex,
    total: state.commits.length,
    shown: commits.length,
    ms: state.logMs,
    hasMore: state.logHasMore && !state.filterQuery && !state.authorFilter && state.timeFilter === 'all',
    loadingMore: state.logLoadingMore,
    rebaseInProgress: Boolean(state.rebaseState?.inProgress),
    rebaseProgress:
      state.rebaseState?.inProgress && state.rebaseState.end
        ? `${state.rebaseState.msgNum}/${state.rebaseState.end}`
        : undefined,
    mergeConflictCount: conflictCount,
    opState: state.opState,
    multiCount: state.selectedHashes.size,
  };
}


export function updateRepo(repo: Repo): void {
  const index = state.repos.findIndex((item) => item.path === repo.path);
  if (index >= 0) state.repos[index] = repo;
}


export const mergeScanned = (scanned: Repo[]): Repo[] => {
  const known = new Map(state.repos.map((repo) => [repo.path, repo]));
  return scanned.map((repo) => {
    const old = known.get(repo.path);
    if (!old) return repo;
    return {
      ...repo,
      branch: old.branch ?? repo.branch,
      detached: old.detached,
      head: old.head || repo.head,
      ahead: old.ahead,
      behind: old.behind,
      dirty: old.dirty,
      lastCommitAt: old.lastCommitAt,
      lang: old.lang !== '—' ? old.lang : repo.lang,
    };
  });
};
