import type { Commit, FileEntry, Repo } from '../types';

export const esc = (value: string): string =>
  String(value).replace(/[&<>"']/g, (ch) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[ch] as string));

export const dirtyTotal = (repo: Repo): number =>
  repo.dirty.staged + repo.dirty.unstaged + repo.dirty.untracked + repo.dirty.conflicted;

/** Unified compact English relative time: <1m "now", <1h "Nm", <24h "Nh",
 *  <7d "Nd", otherwise "M/D" (with year when it differs from the current year). */
export const timeCompact = (epochMs: number): string => {
  if (!epochMs) return '—';
  const mins = Math.max(0, Math.round((Date.now() - epochMs) / 60_000));
  if (mins < 1) return 'now';
  if (mins < 60) return `${mins}m`;
  const hours = Math.floor(mins / 60);
  if (hours < 24) return `${hours}h`;
  const days = Math.floor(hours / 24);
  if (days < 7) return `${days}d`;
  const date = new Date(epochMs);
  const md = `${date.getMonth() + 1}/${date.getDate()}`;
  return date.getFullYear() === new Date().getFullYear() ? md : `${date.getFullYear()}/${md}`;
};

export const relTime = timeCompact;

export const commitDate = (commit: Commit): string => relTime(commit.committedAt);

export const shortSha = (hash: string): string => hash.slice(0, 7);

export const baseName = (path: string): string => path.split('/').pop() ?? path;

export const dirName = (path: string): string => {
  const at = path.lastIndexOf('/');
  return at >= 0 ? path.slice(0, at) : '';
};

/** A stable key for a changes entry: the same file can be staged + unstaged. */
export const changeKey = (file: FileEntry): string => `${file.group}:${file.path}`;

/** Rename/copy entries must move both the old and new paths together. */
export const filePaths = (file: FileEntry): string[] =>
  file.oldPath && file.oldPath !== file.path ? [file.oldPath, file.path] : [file.path];

export const statusLetter = (file: FileEntry): string => {
  if (file.conflict) return 'C';
  return file.status;
};

export const statusClass = (file: FileEntry): string => {
  if (file.conflict) return 'C';
  if (file.untracked) return 'A';
  return file.status;
};

export const stripAnsi = (text: string): string =>
  // eslint-disable-next-line no-control-regex
  text.replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, '');

export const relativeDraftTime = (ts: number): string => {
  const diff = Date.now() - ts;
  if (diff < 60_000) return 'now';
  if (diff < 3_600_000) return `${Math.floor(diff / 60_000)}m`;
  const date = new Date(ts);
  return `${date.getMonth() + 1}/${date.getDate()} ${String(date.getHours()).padStart(2, '0')}:${String(
    date.getMinutes(),
  ).padStart(2, '0')}`;
};

/** Last path segments first, for rtl path ellipsis (docs/02 §3.4). */
export const rtlPath = (path: string): string => path;

export const addDel = (file: { additions: number; deletions: number }): string =>
  `<span class="sum"><i>+${file.additions >= 0 ? file.additions : 0}</i> <b>-${file.deletions >= 0 ? file.deletions : 0}</b></span>`;

export const hunkKey = (prefix: string, index: number): string => `${prefix}:hunk:${index}`;

export const IS_MAC =
  typeof navigator !== 'undefined' && /Mac|iPhone|iPad|iPod/i.test(navigator.platform || navigator.userAgent);

export const MOD_KEY = IS_MAC ? '⌘' : 'Ctrl';
export const MOD_PREFIX = IS_MAC ? '⌘' : 'Ctrl+';
export const TERM_MOD = IS_MAC ? '⌃' : 'Ctrl+';

export const shortcut = (key: string): string => `${MOD_PREFIX}${key}`;
