import { computeGraph, GRAPH_ROW_H, graphSvg, type Graph } from '../graph';
import type { Draft } from '../draft';
import type { Commit, FileEntry, Repo, RepoOpState } from '../types';
import { absTime, avatarChip, basenameOf, highlightMatch, icon, langMeta } from './icons';
import { commitDate, esc, MOD_KEY } from './util';

export const LOG_ROW_HEIGHT = GRAPH_ROW_H;
export const LOG_INITIAL_LIMIT = 60;
export const LOG_PAGE_SIZE = 100;
const VIRTUAL_THRESHOLD = 120;
const OVERSCAN = 14;

const WIDE_CHAR_RE = /[\u1100-\u115F\u2E80-\uA4CF\uAC00-\uD7A3\uF900-\uFAFF\uFE30-\uFE4F\uFF00-\uFF60\uFFE0-\uFFE6]/u;

/** Truncate an author name to at most 6 half-width display columns (CJK counts as 2). */
function shortAuthor(name: string, maxUnits = 6): string {
  let units = 0;
  let i = 0;
  for (const ch of name) {
    const w = WIDE_CHAR_RE.test(ch) ? 2 : 1;
    if (units + w > maxUnits) break;
    units += w;
    i += ch.length;
  }
  return i < name.length ? `${name.slice(0, i)}…` : name;
}

export interface ParsedRef {
  name: string;
  type: 'branch' | 'tag' | 'remote';
}

const REMOTE_PREFIX_RE = /^(origin|upstream|fork|remote|github|gitlab|bitbucket)\//i;

export function parseRef(raw: string): ParsedRef {
  if (raw.startsWith('HEAD -> ')) return { name: raw.slice(8), type: 'branch' };
  if (raw === 'HEAD') return { name: 'HEAD', type: 'branch' };
  if (raw.startsWith('tag: ')) return { name: raw.slice(5), type: 'tag' };
  if (raw.startsWith('tag:')) return { name: raw.slice(4).trim(), type: 'tag' };
  if (REMOTE_PREFIX_RE.test(raw)) return { name: raw, type: 'remote' };
  return { name: raw, type: 'branch' };
}

export function renderRefPills(refs: string[], max = 2): string {
  const parsed = refs.map(parseRef);
  const shown = parsed.slice(0, max);
  const more = parsed.length - shown.length;
  return (
    shown
      .map(
        (ref) =>
          `<span class="ref-pill ${ref.type}" title="${esc(ref.name)}">${icon(
            ref.type === 'tag' ? 'tag' : 'branch',
          )}<span>${esc(ref.name)}</span></span>`,
      )
      .join('') + (more > 0 ? `<span class="ref-more">+${more}</span>` : '')
  );
}

export interface LogFilterState {
  branchAll: boolean;
  filterPath: string | null;
  author: string;
  time: 'all' | 'today' | 'week' | 'month';
  query: string;
  pickaxe?: string;
  pickaxeRegex?: boolean;
  total: number;
  shown: number;
  ms: number;
  hasMore?: boolean;
  loadingMore?: boolean;
  rebaseInProgress?: boolean;
  rebaseProgress?: string;
  mergeConflictCount?: number;
  opState?: RepoOpState;
  multiCount?: number;
}

export function hasActiveLogFilters(filter: LogFilterState): boolean {
  return Boolean(
    filter.branchAll ||
      filter.author ||
      filter.time !== 'all' ||
      filter.filterPath ||
      filter.query.trim() ||
      filter.pickaxe?.trim(),
  );
}

let cachedCommits: Commit[] | null = null;
let cachedGraph: Graph | null = null;

function graphFor(commits: Commit[]): Graph {
  if (cachedCommits === commits && cachedGraph) return cachedGraph;
  cachedCommits = commits;
  cachedGraph = computeGraph(commits);
  return cachedGraph;
}

export function logGraphWidth(commits: Commit[]): number {
  if (!commits.length) return 44;
  return graphFor(commits).width;
}

export function renderLogFilters(repo: Repo, filter: LogFilterState): string {
  const branchValue = filter.branchAll ? '全部引用' : repo.branch ?? 'detached';
  const authorValue = filter.author || '全部作者';
  const timeValue = {
    all: '全部时间',
    today: '今天',
    week: '最近 7 天',
    month: '最近 30 天',
  }[filter.time];
  const pathActive = Boolean(filter.filterPath);
  const pickaxeActive = Boolean(filter.pickaxe?.trim());
  const pickaxeValue = filter.pickaxe?.trim()
    ? `${filter.pickaxeRegex ? '/' : ''}${filter.pickaxe.trim()}${filter.pickaxeRegex ? '/' : ''}`
    : '';

  const primaryChips: { type: string; label: string; value: string; active: boolean; ic: string; title: string }[] = [
    {
      type: 'branch',
      label: '范围',
      value: branchValue,
      active: filter.branchAll,
      ic: 'branch',
      title: 'Log 历史范围：只显示当前分支历史，或显示全部本地 / 远端分支与标签（--all）。切换分支请用主区上方的分支按钮',
    },
    {
      type: 'author',
      label: '作者',
      value: authorValue,
      active: Boolean(filter.author),
      ic: 'user',
      title: '按提交作者筛选全部历史',
    },
    {
      type: 'time',
      label: '时间',
      value: timeValue,
      active: filter.time !== 'all',
      ic: 'clock',
      title: '按提交时间筛选全部历史',
    },
  ];
  // Rarely used filters stay visible only while active; otherwise they live in "更多筛选".
  const activeExtraChips: { type: string; label: string; value: string; active: boolean; ic: string; title: string }[] = [];
  if (pathActive && filter.filterPath) {
    activeExtraChips.push({
      type: 'path',
      label: '路径',
      value: basenameOf(filter.filterPath),
      active: true,
      ic: 'file-search',
      title: '路径筛选：只显示涉及该文件路径的提交',
    });
  }
  if (pickaxeActive) {
    activeExtraChips.push({
      type: 'pickaxe',
      label: '变更搜索',
      value: pickaxeValue,
      active: true,
      ic: 'code',
      title: 'Pickaxe 代码变更搜索：查找新增或删除内容包含关键词的提交（git log -S / -G）',
    });
  }

  const chipHtml = (chip: { type: string; label: string; value: string; active: boolean; ic: string; title: string }): string => `
      <button class="filter-chip ${chip.active ? 'active' : ''}" type="button"
        data-pop="${chip.type}" data-popover-trigger="1"
        title="${esc(chip.title)}${chip.active ? '（已启用）' : ''}">
        ${icon(chip.ic)}
        <span class="filter-label">${chip.label}</span>
        <span class="filter-value">${esc(chip.value)}</span>
        ${icon('chevron-down', 'ic chev')}
      </button>`;

  const moreChip = `
      <button class="filter-chip filter-more${pathActive || pickaxeActive ? ' has-active' : ''}" type="button"
        data-pop="morefilters" data-popover-trigger="1"
        title="更多筛选：按文件路径或代码增删内容（Pickaxe）筛选">
        ${icon('search')}
        <span class="filter-label">更多筛选</span>
        ${icon('chevron-down', 'ic chev')}
      </button>`;

  return (
    primaryChips
      .map(chipHtml)
      .join('') +
    activeExtraChips.map(chipHtml).join('') +
    moreChip +
    (hasActiveLogFilters(filter)
      ? `<button class="filter-reset" type="button" data-action="clear-log-filters">清除筛选</button>`
      : '')
  );
}

export function renderLogBanner(filter: LogFilterState): string {
  let html = '';
  if (filter.rebaseInProgress) {
    html += `
      <div class="log-banner">
        <span>⚠ 交互式变基进行中${filter.rebaseProgress ? `（${esc(filter.rebaseProgress)}）` : ''}</span>
        <span class="spacer"></span>
        <button class="btn primary" type="button" data-act="rebase-continue" ${
          (filter.mergeConflictCount ?? 0) > 0 ? 'disabled title="请先解决所有冲突文件"' : ''
        }>继续</button>
        <button class="btn" type="button" data-act="rebase-skip">跳过</button>
        <button class="btn danger" type="button" data-act="rebase-abort">中止</button>
      </div>`;
  } else if (filter.opState) {
    const label =
      filter.opState === 'merge' ? '合并' : filter.opState === 'cherry-pick' ? 'Cherry-pick' : 'Revert';
    const conflicts = filter.mergeConflictCount ?? 0;
    html += `
      <div class="log-banner">
        <span>⚠ ${esc(label)}进行中${conflicts > 0 ? `（${conflicts} 个冲突待解决）` : '（冲突已解决，可继续完成）'}</span>
        <span class="spacer"></span>
        ${
          conflicts > 0
            ? `<button class="btn primary" type="button" data-action="open-changes">去解决冲突</button>`
            : `<button class="btn primary" type="button" data-opaction="${esc(filter.opState)}:continue">继续${esc(label)}</button>`
        }
        ${
          filter.opState === 'merge'
            ? ''
            : `<button class="btn" type="button" data-opaction="${esc(filter.opState)}:skip">跳过</button>`
        }
        <button class="btn danger" type="button" data-opaction="${esc(filter.opState)}:abort">中止${esc(label)}</button>
      </div>`;
  } else if (filter.mergeConflictCount && filter.mergeConflictCount > 0) {
    html += `
      <div class="log-banner">
        <span>⚠ 工作区有 ${filter.mergeConflictCount} 个文件待解决冲突</span>
        <span class="spacer"></span>
        <button class="btn primary" type="button" data-action="open-changes">去解决冲突</button>
      </div>`;
  }
  if (filter.multiCount && filter.multiCount >= 2) {
    html += `
      <div class="log-banner multi-banner">
        <span>已多选 <b>${filter.multiCount}</b> 个提交（${MOD_KEY}/Shift 点击）</span>
        <span class="spacer"></span>
        ${
          filter.multiCount === 2
            ? `<button class="btn primary" type="button" data-action="compare-selected">对比范围 Diff</button>`
            : ''
        }
        <button class="btn" type="button" data-action="batch-cherry-pick">批量 Cherry-pick (${filter.multiCount})</button>
        <button class="btn" type="button" data-action="clear-multi-select">取消多选</button>
      </div>`;
  }
  return html;
}

function renderCommitRow(
  commit: Commit,
  index: number,
  selectedIndex: number,
  selectedHashes: Set<string> | undefined,
  graph: Graph,
  query: string,
  primaryColor: string,
): string {
  const isMulti = Boolean(selectedHashes && selectedHashes.size > 1 && selectedHashes.has(commit.hash));
  const selected = index === selectedIndex || isMulti;
  const parsed = commit.refs.map(parseRef);
  const localRefs = commit.refs.filter((_, i) => parsed[i]?.type !== 'remote');
  const displayRefs = localRefs.length ? localRefs : commit.refs.slice(0, 1);
  const refs = renderRefPills(displayRefs, 2);
  const merge = commit.parents.length > 1 ? `<span class="merge-mark" title="merge commit">${icon('merge')}</span>` : '';
  return `
    <div class="commit-row ${index === selectedIndex ? 'selected' : ''}${isMulti ? ' multi-selected' : ''}" role="button" tabindex="-1"
      data-commit="${index}" data-hash="${esc(commit.hash)}"
      title="${esc(commit.subject)} · ${esc(commit.shortHash)} — ${esc(absTime(commit.committedAt))}">
      <span class="lane-cell ${graph.clipped ? 'clipped' : ''}">${graphSvg(graph.rows[index], graph.width, selected, primaryColor)}</span>
      <span class="commit-subject-cell">
        ${refs ? `<span class="refs">${refs}</span>` : ''}
        ${merge}
        <span class="commit-subject">${highlightMatch(commit.subject, query)}</span>
        ${refs ? '' : `<span class="commit-hash">${esc(commit.shortHash)}</span>`}
      </span>
      <span class="commit-author-cell" title="${esc(commit.author.name)}">
        ${avatarChip(commit.author.name, 'mini-avatar')}
        <span class="commit-author-name">${highlightMatch(shortAuthor(commit.author.name), query)}</span>
      </span>
      <span class="commit-date-cell">${esc(commitDate(commit))}</span>
    </div>`;
}

const loadMoreRow = (hasMore: boolean, loadingMore: boolean): string => {
  if (!hasMore) return '';
  return `<div class="logmore" data-act="loadmorelog">${
    loadingMore ? '正在加载更多提交…' : `向下滚动或点击加载更早提交（+${LOG_PAGE_SIZE}）`
  }</div>`;
};

export function renderLogRows(
  repo: Repo,
  commits: Commit[],
  selectedIndex: number,
  opts: {
    query?: string;
    filterPath?: string | null;
    filtering?: boolean;
    loading?: boolean;
    scrollTop?: number;
    viewportHeight?: number;
    hasMore?: boolean;
    loadingMore?: boolean;
    selectedHashes?: Set<string>;
  } = {},
): string {
  if (!commits.length) {
    if (opts.loading) {
      return `
      <div class="empty-log">
        <span class="empty-icon">${icon('history')}</span>
        <strong>正在读取提交历史…</strong>
        <span>会先显示最近的提交，向下滚动继续加载更早的历史。</span>
      </div>`;
    }
    let title = '没有可显示的提交';
    let desc = '这个仓库还没有提交记录。';
    if (opts.filterPath) {
      title = '这个文件还没有提交历史';
      desc = `没有找到涉及 ${opts.filterPath} 的提交。`;
    } else if (opts.filtering) {
      title = '没有匹配的提交';
      desc = '试试更短的关键词，或清除筛选后再看。';
    }
    return `
      <div class="empty-log">
        <span class="empty-icon">${icon(opts.filterPath ? 'file-search' : 'history')}</span>
        <strong>${esc(title)}</strong>
        <span>${esc(desc)}</span>
        ${opts.filtering ? `<button type="button" data-action="clear-log-filters">清除筛选</button>` : ''}
      </div>`;
  }

  const graph = graphFor(commits);
  const primaryColor = langMeta(repo.lang).color;
  const query = opts.query ?? '';
  const footer = loadMoreRow(Boolean(opts.hasMore), Boolean(opts.loadingMore));

  if (commits.length <= VIRTUAL_THRESHOLD) {
    return (
      commits
        .map((commit, index) => renderCommitRow(commit, index, selectedIndex, opts.selectedHashes, graph, query, primaryColor))
        .join('') + footer
    );
  }

  const scrollTop = Math.max(0, opts.scrollTop ?? 0);
  const viewportHeight = Math.max(400, opts.viewportHeight ?? 600);
  const start = Math.max(0, Math.floor(scrollTop / LOG_ROW_HEIGHT) - OVERSCAN);
  const visibleCount = Math.ceil(viewportHeight / LOG_ROW_HEIGHT) + OVERSCAN * 2;
  const end = Math.min(commits.length, start + visibleCount);
  const totalHeight = commits.length * LOG_ROW_HEIGHT + (opts.hasMore ? 30 : 0);

  let slice = '';
  for (let i = start; i < end; i += 1) {
    slice += renderCommitRow(commits[i], i, selectedIndex, opts.selectedHashes, graph, query, primaryColor);
  }
  if (end >= commits.length && footer) slice += footer;

  return `<div class="logvirt" style="height:${totalHeight}px;position:relative;min-width:0;overflow:hidden">
    <div style="position:absolute;left:0;right:0;top:${start * LOG_ROW_HEIGHT}px;min-width:0">${slice}</div>
  </div>`;
}

export function renderLogFooter(filter: LogFilterState): string {
  const filtering = hasActiveLogFilters(filter);
  const countText = filtering
    ? filter.hasMore
      ? `已加载 ${filter.shown} 个匹配提交`
      : `匹配 ${filter.shown} 个提交`
    : filter.hasMore
      ? `已加载最近 ${filter.total} 个提交`
      : `${filter.total} 个提交`;
  return `
    <span class="foot-count">${countText}</span>
    <span class="spacer"></span>
    ${filtering ? `<button class="foot-btn" type="button" data-action="clear-log-filters">清除筛选</button>` : ''}
    ${
      filter.hasMore
        ? `<button class="foot-btn" type="button" data-act="loadmorelog">${
            filter.loadingMore ? '加载中…' : `加载更早的提交 (+${LOG_PAGE_SIZE})`
          }</button>`
        : ''
    }
    <span class="foot-hint"><kbd>↑</kbd><kbd>↓</kbd> 导航 · <kbd>${MOD_KEY}</kbd>/Shift 点击多选</span>`;
}

export function renderQuickChanges(
  repo: Repo,
  files: FileEntry[],
  draft: Draft | null,
): { className: string; clickable: boolean; html: string } {
  if (!files.length) {
    const syncParts: string[] = [];
    if (repo.ahead && repo.ahead > 0) syncParts.push(`↑${repo.ahead} 待推送`);
    if (repo.behind && repo.behind > 0) syncParts.push(`↓${repo.behind} 待拉取`);
    const syncText = syncParts.length ? syncParts.join(' · ') : repo.ahead === null ? '无上游分支' : '✓ 已同步';
    return {
      className: 'quick-changes clean',
      clickable: false,
      html: `
        <span class="qc-icon clean">${icon('check')}</span>
        <span class="qc-main">
          <strong>工作区干净</strong>
          <span class="qc-clean-text">没有未提交的更改 · ${esc(repo.branch ?? 'detached')}</span>
        </span>
        <span class="spacer"></span>
        <span class="qc-hint">${esc(syncText)}</span>`,
    };
  }
  const additions = files.reduce((s, f) => s + Math.max(0, f.additions), 0);
  const deletions = files.reduce((s, f) => s + Math.max(0, f.deletions), 0);
  const staged = files.filter((f) => f.group === 'staged').length;
  const conflicts = files.filter((f) => f.conflict).length;
  const firstLine = draft ? draft.text.split('\n')[0] ?? '' : '';
  return {
    className: 'quick-changes',
    clickable: true,
    html: `
      <span class="qc-icon">${icon('file')}</span>
      <span class="qc-main">
        <strong>${files.length} 个未提交更改${conflicts ? `（${conflicts} 冲突）` : ''}</strong>
        <span class="qc-stats"><span class="plus">+${additions}</span><span class="minus">−${deletions}</span></span>
        ${draft ? `<span class="qc-draft" title="${esc(draft.text)}">草稿 · ${esc(firstLine)}</span>` : ''}
      </span>
      <span class="qc-actions">
        <span class="qc-open">${icon('unified')} 查看并提交 <span class="qc-hint">已暂存 ${staged}/${files.length}</span></span>
      </span>`,
  };
}
