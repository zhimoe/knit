import type { Repo } from '../types';
import type { RepoFilter, RepoSort } from '../state';
import { basenameOf, clockTime, highlightMatch, icon, langMeta, shortPath, timeCompact, tint } from './icons';
import { dirtyTotal, esc } from './util';

export interface SidebarOptions {
  repos: Repo[];
  excluded: string[];
  excludedOpen: boolean;
  query: string;
  selectedId: string;
  lastRefresh: number;
  rootPath?: string;
  extraRootsCount?: number;
  gitAvailable?: boolean;
  repoFilter?: RepoFilter;
  repoSort?: RepoSort;
}

export interface SidebarRender {
  html: string;
  meta: string;
  foot: string;
  visible: Repo[];
  activeCount: number;
}

/** Subsequence match: "kt" finds "knit", matching docs/01 §4. */
const isSubsequence = (hay: string, needle: string): boolean => {
  if (!needle) return true;
  let at = 0;
  for (let i = 0; i < hay.length && at < needle.length; i += 1) {
    if (hay[i] === needle[at]) at += 1;
  }
  return at === needle.length;
};

const matches = (repo: Repo, query: string): boolean => {
  if (!query.trim()) return true;
  const tokens = query.trim().toLowerCase().split(/\s+/).filter(Boolean);
  const hay = `${repo.name} ${repo.branch ?? ''} ${repo.path} ${repo.lang}`.toLowerCase();
  // Subsequence matching is for repository/branch names; matching it across
  // paths/languages would make short queries ("kt") hit almost everything.
  const nameHay = `${repo.name} ${repo.branch ?? ''}`.toLowerCase();
  return tokens.every((tok) => hay.includes(tok) || isSubsequence(nameHay, tok));
};

export const visibleRepos = (repos: Repo[], excluded: string[], query: string): Repo[] =>
  repos.filter((repo) => !excluded.includes(repo.path) && matches(repo, query));

function renderRepoRow(repo: Repo, excluded: boolean, selectedId: string, query: string): string {
  const lm = langMeta(repo.lang);
  const total = dirtyTotal(repo);
  const conflicted = repo.dirty.conflicted > 0;
  const ahead =
    repo.ahead && repo.ahead > 0
      ? `<span class="sync-badge ahead" title="领先远端 ${repo.ahead} 个提交">${icon('arrow-up')}${repo.ahead}</span>`
      : '';
  const behind =
    repo.behind && repo.behind > 0
      ? `<span class="sync-badge behind" title="落后远端 ${repo.behind} 个提交">${icon('arrow-down')}${repo.behind}</span>`
      : '';
  const dirtyBadge = conflicted
    ? `<span class="dirty-badge conf" title="${repo.dirty.conflicted} 个冲突文件">冲突 ${repo.dirty.conflicted}</span>`
    : total > 0
      ? `<span class="dirty-badge" title="${total} 个未提交更改">${total}</span>`
      : '';
  const branchText = repo.branch ?? (repo.detached ? 'detached' : 'HEAD');
  return `
    <div class="repo-row ${excluded ? 'excluded-row' : ''} ${repo.id === selectedId && !excluded ? 'active' : ''}"
      role="listitem" ${excluded ? '' : `tabindex="0" data-repo="${esc(repo.path)}"`}
      title="${esc(shortPath(repo.path))}">
      <span class="lang-square" style="background:${tint(lm.color, 0.13)};color:${lm.color};border-color:${tint(
        lm.color,
        0.16,
      )}">${esc(lm.short)}</span>
      <span class="repo-info">
        <span class="repo-line1">
          <span class="repo-name">${highlightMatch(repo.name, query)}</span>
          <span class="repo-badges">${ahead}${behind}${dirtyBadge}</span>
        </span>
        <span class="repo-line2">
          ${icon('branch')}
          <span class="repo-branch">${highlightMatch(branchText, query)}</span>
          <span class="dot">·</span>
          <span class="repo-time">${esc(timeCompact(repo.lastCommitAt))}</span>
        </span>
      </span>
      ${
        excluded
          ? ''
          : `<button class="repo-action repo-more" type="button" data-repo-menu="${esc(repo.path)}" title="更多仓库操作" aria-label="更多仓库操作">${icon('more')}</button>`
      }
      <button class="repo-action" type="button" ${
        excluded
          ? `data-restore="${esc(repo.path)}" title="恢复到仓库列表"`
          : `data-exclude="${esc(repo.path)}" title="从列表排除"`
      }>${icon(excluded ? 'eye' : 'eye-off')}</button>
    </div>`;
}

function renderHandRow(repo: Repo, selectedId: string, query: string): string {
  const total = dirtyTotal(repo);
  const conflicted = repo.dirty.conflicted > 0;
  const ahead =
    repo.ahead && repo.ahead > 0
      ? `<span class="sync-badge ahead" title="领先远端 ${repo.ahead} 个提交">${icon('arrow-up')}${repo.ahead}</span>`
      : '';
  const behind =
    repo.behind && repo.behind > 0
      ? `<span class="sync-badge behind" title="落后远端 ${repo.behind} 个提交">${icon('arrow-down')}${repo.behind}</span>`
      : '';
  const dirtyBadge = conflicted
    ? `<span class="dirty-badge conf" title="${repo.dirty.conflicted} 个冲突文件">冲突 ${repo.dirty.conflicted}</span>`
    : total > 0
      ? `<span class="dirty-badge" title="${total} 个未提交更改">${total}</span>`
      : '';
  const branchText = repo.branch ?? (repo.detached ? 'detached' : 'HEAD');
  const tag = repo.handId ? `hand:${repo.handId}` : 'wt';
  return `
    <div class="repo-row hand-row ${repo.id === selectedId ? 'active' : ''}"
      role="listitem" tabindex="0" data-repo="${esc(repo.path)}"
      title="工作树（Worktree）· ${esc(shortPath(repo.path))}">
      <span class="hand-pill" title="${esc(
        repo.handId ? `Hand 工作树 · 独立分支的附加工作目录（hand:${repo.handId}）` : 'Worktree 附加工作目录',
      )}">${esc(tag)}</span>
      <span class="repo-info">
        <span class="repo-line1">
          <span class="repo-branch">${highlightMatch(branchText, query)}</span>
          <span class="repo-badges">${ahead}${behind}${dirtyBadge}</span>
        </span>
      </span>
    </div>`;
}

const matchesFilter = (repo: Repo, filter: RepoFilter): boolean => {
  if (filter === 'dirty') return dirtyTotal(repo) > 0;
  if (filter === 'sync') return (repo.ahead ?? 0) > 0 || (repo.behind ?? 0) > 0;
  if (filter === 'conflict') return repo.dirty.conflicted > 0;
  return true;
};

const sortRepos = (list: Repo[], sort: RepoSort): Repo[] => {
  const out = [...list];
  if (sort === 'recent') {
    out.sort((a, b) => b.lastCommitAt - a.lastCommitAt || a.name.localeCompare(b.name));
  } else if (sort === 'dirty') {
    out.sort(
      (a, b) =>
        b.dirty.conflicted - a.dirty.conflicted ||
        dirtyTotal(b) - dirtyTotal(a) ||
        b.lastCommitAt - a.lastCommitAt ||
        a.name.localeCompare(b.name),
    );
  } else {
    out.sort((a, b) => a.name.localeCompare(b.name));
  }
  return out;
};

const SORT_LABELS: Record<RepoSort, string> = {
  name: '名称',
  recent: '最近提交',
  dirty: '改动优先',
};

export const renderSidebar = ({
  repos,
  excluded,
  excludedOpen,
  query,
  selectedId,
  lastRefresh,
  rootPath = '',
  extraRootsCount = 0,
  gitAvailable = true,
  repoFilter = 'all',
  repoSort = 'name',
}: SidebarOptions): SidebarRender => {
  const activeAll = repos.filter((repo) => !excluded.includes(repo.path));
  const excludedRepos = repos.filter((repo) => excluded.includes(repo.path));
  const normKey = (p: string): string => p.replace(/\\/g, '/').replace(/\/+$/, '').toLowerCase();
  const activeByPath = new Map(activeAll.map((r) => [normKey(r.path), r]));
  const handsByParent = new Map<string, Repo[]>();
  const topRepos: Repo[] = [];
  for (const r of activeAll) {
    const parentKey = r.worktreeOf ? normKey(r.worktreeOf) : '';
    if (parentKey && activeByPath.has(parentKey)) {
      const list = handsByParent.get(parentKey) ?? [];
      list.push(r);
      handsByParent.set(parentKey, list);
    } else {
      topRepos.push(r);
    }
  }

  const dirtyCount = activeAll.filter((r) => dirtyTotal(r) > 0).length;
  const syncCount = activeAll.filter((r) => (r.ahead ?? 0) > 0 || (r.behind ?? 0) > 0).length;
  const conflictCount = activeAll.filter((r) => r.dirty.conflicted > 0).length;
  const effectiveFilter: RepoFilter = repoFilter === 'conflict' && conflictCount === 0 ? 'all' : repoFilter;

  const visibleTop = sortRepos(
    topRepos.filter((repo) => {
      const selfHit = matchesFilter(repo, effectiveFilter) && matches(repo, query);
      if (selfHit) return true;
      const kids = handsByParent.get(normKey(repo.path)) ?? [];
      return kids.some((k) => matchesFilter(k, effectiveFilter) && matches(k, query));
    }),
    repoSort,
  );
  const visible: Repo[] = [];
  const rowsHtmlParts: string[] = [];
  for (const repo of visibleTop) {
    visible.push(repo);
    rowsHtmlParts.push(renderRepoRow(repo, false, selectedId, query));
    const kids = sortRepos(handsByParent.get(normKey(repo.path)) ?? [], 'recent');
    for (const kid of kids) {
      if (effectiveFilter !== 'all' && !matchesFilter(kid, effectiveFilter)) continue;
      if (query.trim() && !matches(kid, query) && !matches(repo, query)) continue;
      visible.push(kid);
      rowsHtmlParts.push(renderHandRow(kid, selectedId, query));
    }
  }
  const matchedExcluded = excludedRepos.filter((repo) => matches(repo, query));

  const metaTopParts = [
    `<span class="meta-strong">${activeAll.length} 个仓库</span>`,
    `<span class="dot">·</span>`,
    `<span>${excluded.length} 已排除</span>`,
  ];
  if (query.trim() || effectiveFilter !== 'all') {
    metaTopParts.push(`<span class="dot">·</span><span>显示 ${visible.length}</span>`);
  }
  const filterRow =
    activeAll.length > 0
      ? `<div class="sidebar-filter-row" role="group" aria-label="仓库状态筛选">
          <button class="sf-chip${effectiveFilter === 'all' ? ' active' : ''}" type="button" data-repofilter="all">全部</button>
          <button class="sf-chip${effectiveFilter === 'dirty' ? ' active' : ''}" type="button" data-repofilter="dirty">有改动${dirtyCount ? ` <b>${dirtyCount}</b>` : ''}</button>
          <button class="sf-chip${effectiveFilter === 'sync' ? ' active' : ''}" type="button" data-repofilter="sync">待同步${syncCount ? ` <b>${syncCount}</b>` : ''}</button>
          ${
            conflictCount > 0
              ? `<button class="sf-chip danger${effectiveFilter === 'conflict' ? ' active' : ''}" type="button" data-repofilter="conflict">冲突 <b>${conflictCount}</b></button>`
              : ''
          }
        </div>`
      : '';
  const meta = `
    <div class="list-meta-row">
      <span class="list-meta-counts">${metaTopParts.join('')}</span>
      ${
        activeAll.length > 1
          ? `<button class="sidebar-sort-btn" type="button" data-action="cycle-repo-sort" title="切换仓库排序方式（名称 / 最近提交 / 改动优先）">排序: ${SORT_LABELS[repoSort]}</button>`
          : ''
      }
    </div>
    ${filterRow}`;

  let html = '';
  if (!gitAvailable) {
    html += `
      <div class="repo-list-empty" style="margin-bottom:8px;color:var(--red)">
        ${icon('x')}
        <div>未检测到 Git 可执行文件</div>
        <div style="font-size:10.5px;color:var(--muted);line-height:1.5">请安装 Git for Windows（git-scm.com）并确保 git 已加入 PATH，然后重启 Knit。</div>
      </div>`;
  }
  if (!repos.length) {
    const hasWorkspace = Boolean(rootPath) || extraRootsCount > 0;
    html += !hasWorkspace
      ? `
      <div class="repo-list-empty">
        ${icon('folder')}
        <div>尚未设置工作区根目录</div>
        <div style="font-size:10.5px;color:var(--muted);line-height:1.5">选择一个存放代码仓库的文件夹，Knit 将自动发现其中的 Git 仓库；也可以直接添加已有仓库。</div>
        <button type="button" data-action="change-root">选择根目录</button>
        <button type="button" data-action="add-root">添加目录 / 仓库</button>
      </div>`
      : `
      <div class="repo-list-empty">
        ${icon('folder')}
        <div>当前工作区还没有发现 Git 仓库</div>
        <button type="button" data-action="change-root">选择根目录</button>
        <button type="button" data-action="add-root">添加目录 / 仓库</button>
      </div>`;
  } else if (!visible.length && !matchedExcluded.length) {
    html +=
      effectiveFilter !== 'all' && !query.trim()
        ? `
      <div class="repo-list-empty">
        ${icon('check')}
        <div>当前筛选下没有仓库</div>
        <button type="button" data-repofilter="all">显示全部仓库</button>
      </div>`
        : `
      <div class="repo-list-empty">
        ${icon('search')}
        <div>没有匹配 “${esc(query)}” 的仓库</div>
        <button type="button" data-action="clear-repo-search">清除搜索</button>
      </div>`;
  } else {
    html += rowsHtmlParts.join('');
  }

  if (excludedRepos.length || excluded.length) {
    const open = excludedOpen || Boolean(query.trim());
    const excludedRows = matchedExcluded.length
      ? matchedExcluded.map((repo) => renderRepoRow(repo, true, selectedId, query)).join('')
      : excluded
          .filter((p) => !repos.some((r) => r.path === p))
          .map(
            (p) => `
          <div class="repo-row excluded-row" role="listitem" title="${esc(shortPath(p))}">
            <span class="lang-square" style="background:rgba(128,136,154,.12);color:var(--muted);border-color:rgba(128,136,154,.18)">GIT</span>
            <span class="repo-info">
              <span class="repo-line1"><span class="repo-name">${esc(basenameOf(p))}</span></span>
              <span class="repo-line2"><span class="repo-branch">${esc(shortPath(p))}</span></span>
            </span>
            <button class="repo-action" type="button" data-restore="${esc(p)}" title="恢复到仓库列表">${icon('eye')}</button>
          </div>`,
          )
          .join('');
    if (excludedRepos.length || excludedRows) {
      html += `
        <div class="excluded-section">
          <button class="excluded-toggle" type="button" data-toggle-excluded="1" title="${open ? '收起已排除仓库' : '展开已排除仓库'}">
            ${icon(open ? 'chevron-down' : 'chevron-right')}
            <span>已排除</span>
            <span class="excluded-count">${excluded.length}</span>
          </button>
          ${open ? `<div class="excluded-list">${excludedRows}</div>` : ''}
        </div>`;
    }
  }

  const foot = `
    <span class="foot-dot" title="已索引仓库"></span>
    <span class="foot-repos" title="${repos.length} 个仓库已索引">${repos.length} 仓库</span>
    <span class="sep">·</span>
    <span title="已启用（未排除）的仓库">${activeAll.length} 启用</span>
    <span class="spacer"></span>
    <span class="foot-refresh" title="仓库状态最近一次刷新时间（本地时间）">${
      lastRefresh ? `状态刷新 ${clockTime(lastRefresh)}` : '状态未刷新'
    }</span>`;

  return { html, meta, foot, visible, activeCount: activeAll.length };
};
