import type { Commit, FileEntry, Repo } from '../types';
import { basenameOf, icon } from './icons';
import { esc, shortcut } from './util';

export const renderBranchFilterPopover = (repo: Repo, branchAll: boolean): string => `
  <div class="pop-head">
    <span class="pop-title">分支范围</span>
    <span class="pop-sub">${esc(repo.name)}</span>
  </div>
  <div class="filter-list">
    <button class="filter-option ${!branchAll ? 'active' : ''}" type="button" data-branchall="0">
      <span class="filter-check">${!branchAll ? icon('check') : ''}</span>
      <span class="branch-ico">${icon('branch')}</span>
      <span class="filter-option-main">
        <span>当前分支 · ${esc(repo.branch ?? 'detached')}</span>
        <span class="filter-option-sub">仅查看当前分支 HEAD 历史</span>
      </span>
    </button>
    <button class="filter-option ${branchAll ? 'active' : ''}" type="button" data-branchall="1">
      <span class="filter-check">${branchAll ? icon('check') : ''}</span>
      <span class="branch-ico">${icon('branch')}</span>
      <span class="filter-option-main">
        <span>全部引用（--all）</span>
        <span class="filter-option-sub">显示所有本地分支、远端分支与标签</span>
      </span>
    </button>
  </div>
  <div class="pop-foot">${icon('branch')} 切换 / 新建分支请点击主区上方的分支按钮；这里仅筛选 Log 显示范围</div>`;

export const renderAuthorFilterPopover = (repo: Repo, authors: string[], current: string): string => `
  <div class="pop-head">
    <span class="pop-title">作者筛选</span>
    <span class="pop-sub">${esc(repo.name)}</span>
  </div>
  <div class="filter-list">
    <button class="filter-option ${!current ? 'active' : ''}" type="button" data-author="">
      <span class="filter-check">${!current ? icon('check') : ''}</span>
      <span class="branch-ico">${icon('user')}</span>
      <span class="filter-option-main"><span>全部作者</span><span class="filter-option-sub">不限制提交作者</span></span>
    </button>
    ${authors
      .map(
        (name) => `
      <button class="filter-option ${name === current ? 'active' : ''}" type="button" data-author="${esc(name)}">
        <span class="filter-check">${name === current ? icon('check') : ''}</span>
        <span class="branch-ico">${icon('user')}</span>
        <span class="filter-option-main"><span>${esc(name)}</span></span>
      </button>`,
      )
      .join('')}
  </div>
  <div class="pop-foot">${icon('user')} 按提交作者过滤当前 Log</div>`;

export const renderTimeFilterPopover = (repo: Repo, current: string): string => {
  const options: [string, string, string][] = [
    ['all', '全部时间', '不限制提交时间'],
    ['today', '今天', '最近 24 小时内的提交'],
    ['week', '最近 7 天', '从当前时间向前 7 天'],
    ['month', '最近 30 天', '从当前时间向前 30 天'],
  ];
  return `
    <div class="pop-head">
      <span class="pop-title">时间筛选</span>
      <span class="pop-sub">${esc(repo.name)}</span>
    </div>
    <div class="filter-list">
      ${options
        .map(
          ([key, label, sub]) => `
        <button class="filter-option ${key === current ? 'active' : ''}" type="button" data-time="${key}">
          <span class="filter-check">${key === current ? icon('check') : ''}</span>
          <span class="branch-ico">${icon('clock')}</span>
          <span class="filter-option-main"><span>${label}</span><span class="filter-option-sub">${sub}</span></span>
        </button>`,
        )
        .join('')}
    </div>
    <div class="pop-foot">${icon('clock')} 时间筛选只影响 Log 列表</div>`;
};

export const renderPathFilterPopover = (
  repo: Repo,
  current: string | null,
  changes: FileEntry[],
  commitFiles: FileEntry[],
): string => {
  const seen = new Set<string>();
  const items: { path: string; sub: string }[] = [];
  if (current) {
    seen.add(current);
    items.push({ path: current, sub: current });
  }
  for (const f of changes) {
    if (!seen.has(f.path)) {
      seen.add(f.path);
      items.push({ path: f.path, sub: `未提交更改 · ${f.path}` });
    }
  }
  for (const f of commitFiles) {
    if (!seen.has(f.path)) {
      seen.add(f.path);
      items.push({ path: f.path, sub: f.path });
    }
  }
  return `
    <div class="pop-head">
      <span class="pop-title">路径筛选</span>
      <span class="pop-sub">${esc(repo.name)}</span>
    </div>
    <div class="filter-list">
      <button class="filter-option ${!current ? 'active' : ''}" type="button" data-filterpath="">
        <span class="filter-check">${!current ? icon('check') : ''}</span>
        <span class="branch-ico">${icon('file-search')}</span>
        <span class="filter-option-main"><span>全部路径</span><span class="filter-option-sub">不限制文件</span></span>
      </button>
      ${items
        .slice(0, 12)
        .map(
          (item) => `
        <button class="filter-option ${current === item.path ? 'active' : ''}" type="button" data-filterpath="${esc(
          item.path,
        )}">
          <span class="filter-check">${current === item.path ? icon('check') : ''}</span>
          <span class="branch-ico">${icon('file')}</span>
          <span class="filter-option-main">
            <span>${esc(basenameOf(item.path))}</span>
            <span class="filter-option-sub">${esc(item.sub)}</span>
          </span>
        </button>`,
        )
        .join('')}
    </div>
    <div class="pop-foot">${icon('file-search')} 选择文件后只显示涉及该文件的提交</div>`;
};

export const renderPickaxePopover = (repo: Repo, query: string, isRegex: boolean): string => `
  <div class="pop-head">
    <span class="pop-title">代码内容搜索（Pickaxe）</span>
    <span class="pop-sub">${esc(repo.name)}</span>
  </div>
  <div style="padding:10px 12px;display:flex;flex-direction:column;gap:8px">
    <input class="field-input" id="pickaxeInput" value="${esc(query)}"
      placeholder="搜索增删的代码片段或标识符…" autocomplete="off" spellcheck="false">
    <label class="check-wrap">
      <input type="checkbox" id="pickaxeRegex" ${isRegex ? 'checked' : ''}>
      <span class="check-box">${icon('check')}</span>
      <span>正则表达式模式（git log -G）</span>
    </label>
    <div style="display:flex;gap:6px;justify-content:flex-end;margin-top:2px">
      ${query ? `<button class="btn" type="button" id="pickaxeClearBtn" style="height:26px;font-size:11px">清除</button>` : ''}
      <button class="btn primary" type="button" id="pickaxeApplyBtn" style="height:26px;font-size:11px">搜索提交</button>
    </div>
  </div>
  <div class="pop-foot">${icon('code')} 默认使用 git log -S 精确匹配变更次数变化</div>`;

export const renderHistoryPopover = (history: string[]): string => `
  <div class="pop-head">
    <span class="pop-title">最近提交信息</span>
    <span class="pop-sub">本地记忆</span>
  </div>
  <div class="history-list">
    ${
      history.length
        ? history
            .slice(0, 10)
            .map(
              (text) => `
            <button class="history-item" type="button" data-usemsg="${esc(text)}">
              <div class="history-item-top"><span class="history-tag">历史</span></div>
              <div class="history-text">${esc(text.split('\n')[0] ?? '')}</div>
            </button>`,
            )
            .join('')
        : `<div class="history-empty">还没有提交历史（提交成功后自动记录）</div>`
    }
  </div>`;

const cmdOption = (
  cmd: string,
  iconName: string,
  title: string,
  sub: string,
  opts: { disabled?: boolean; danger?: boolean } = {},
): string => `
    <button class="filter-option${opts.danger ? ' danger' : ''}" type="button" data-cmd="${cmd}" ${
      opts.disabled ? 'disabled style="opacity:.45;cursor:not-allowed"' : ''
    }>
      <span class="branch-ico"${opts.danger ? ' style="color:var(--red)"' : ''}>${icon(iconName)}</span>
      <span class="filter-option-main">
        <span${opts.danger ? ' style="color:var(--red)"' : ''}>${title}</span>
        <span class="filter-option-sub">${sub}</span>
      </span>
    </button>`;

const cmdGroup = (title: string, items: string[]): string => {
  const body = items.filter(Boolean).join('');
  if (!body) return '';
  return `<div class="cmd-group" data-cmd-group="1">
    <div class="cmd-group-title">${title}</div>
    ${body}
  </div>`;
};

export const renderCommandPalette = (
  repo: Repo | null,
  isProtected: boolean,
  commit: Commit | null,
): string => {
  const branch = esc(repo?.branch ?? 'detached');
  const repoName = esc(repo?.name ?? '');
  const common = repo
    ? [
        cmdOption('branches', 'branch', '分支 / 标签 / 远端管理…', 'branch / tag / remote'),
        cmdOption('fetch', 'refresh', 'Fetch 当前仓库远端', `git fetch --all --prune · ${repoName}`),
        cmdOption('pull', 'arrow-down', 'Pull 当前分支', `git pull · ${branch}`),
        cmdOption('push', 'arrow-up', 'Push 当前分支', `git push · ${branch}`),
        cmdOption('pull-rebase', 'arrow-down', 'Pull --rebase 当前分支', 'git pull --rebase'),
      ]
    : [];
  const workspace = [
    cmdOption('fetch-all', 'refresh', 'Fetch 全部工作区仓库', '并发拉取侧栏所有启用仓库的远端更新'),
    cmdOption('add-root', 'folder-plus', '添加本地目录 / 仓库…', '补扫主根目录之外或更深层的仓库'),
    cmdOption('new-repo', 'plus', '克隆 / 初始化仓库…', 'git clone / git init'),
    cmdOption('settings', 'gear', '应用设置与工作区规则…', '根目录 / 扫描 / 编辑器 / 终端 / 受保护分支'),
  ];
  const history = repo
    ? [
        cmdOption('reflog', 'undo', 'Reflog 历史与安全撤销…', 'git reflog / 回退误操作'),
        cmdOption('worktree', 'folder', 'Worktree / Hand 工作树管理…', 'git worktree · 附加工作目录'),
        commit
          ? cmdOption('rebase', 'branch', `交互式变基（Rebase -i onto ${esc(commit.shortHash)}）…`, 'git rebase -i')
          : '',
        commit
          ? cmdOption('reset-soft', 'undo', `Reset --soft 到 ${esc(commit.shortHash)}`, '保留暂存区和工作区')
          : '',
        commit
          ? cmdOption('reset-mixed', 'undo', `Reset --mixed 到 ${esc(commit.shortHash)}`, '重置暂存区，保留工作区')
          : '',
      ]
    : [];
  const danger = repo
    ? [
        commit
          ? cmdOption(
              'reset-hard',
              'undo',
              `Reset --hard 到 ${esc(commit.shortHash)}（已跟踪改动先保存快照）…`,
              '丢弃工作区改动',
              { danger: true },
            )
          : '',
        cmdOption(
          isProtected ? '' : 'push-force',
          'arrow-up',
          `Push --force-with-lease${isProtected ? `（${branch} 受保护已禁用）` : '…'}`,
          '安全强推 · 仅当前仓库',
          { danger: true, disabled: isProtected },
        ),
      ]
    : [];
  return `
  <div class="pop-head">
    <span class="pop-title">命令面板</span>
    <span class="pop-sub">${esc(repo?.name ?? '未选择仓库')} · ${shortcut('K')}</span>
  </div>
  <div style="padding:7px 8px 3px">
    <input class="field-input" id="cmdPaletteInput" placeholder="输入命令关键词筛选（↑↓ 选择，Enter 执行）…" autocomplete="off" spellcheck="false" style="height:28px;font-size:11.5px">
  </div>
  <div class="filter-list" id="cmdPaletteList">
    ${cmdGroup('常用', common)}
    ${cmdGroup('工作区', workspace)}
    ${cmdGroup('历史与恢复', history)}
    ${cmdGroup('危险操作', danger)}
  </div>
  ${
    repo
      ? ''
      : `<div class="pop-foot">${icon('branch')} 请先在左侧选择一个仓库，以使用分支 / 远端 / 历史操作</div>`
  }`;
};

export const renderSidebarMorePopover = (): string => `
  <div class="pop-head">
    <span class="pop-title">工作区操作</span>
    <span class="pop-sub">根目录与扫描</span>
  </div>
  <div class="filter-list">
    <button class="filter-option" type="button" data-sidemenu="rescan">
      <span class="branch-ico">${icon('folder-search')}</span>
      <span class="filter-option-main"><span>重新扫描根目录</span><span class="filter-option-sub">更新仓库列表与状态</span></span>
    </button>
    <button class="filter-option" type="button" data-sidemenu="add-root">
      <span class="branch-ico">${icon('folder-plus')}</span>
      <span class="filter-option-main"><span>添加目录 / 仓库…</span><span class="filter-option-sub">补扫根目录之外的仓库</span></span>
    </button>
    <button class="filter-option" type="button" data-sidemenu="root-settings">
      <span class="branch-ico">${icon('gear')}</span>
      <span class="filter-option-main"><span>根目录与扫描规则…</span><span class="filter-option-sub">深度 / 排除目录 / 已排除仓库</span></span>
    </button>
  </div>
  <div class="pop-foot">${icon('folder')} 这些是低频维护操作；日常刷新使用「全部」Fetch</div>`;

export const renderToolsPopover = (): string => `
  <div class="pop-head">
    <span class="pop-title">仓库工具</span>
    <span class="pop-sub">低频恢复与工作树</span>
  </div>
  <div class="filter-list">
    <button class="filter-option" type="button" data-cmd="reflog">
      <span class="branch-ico">${icon('undo')}</span>
      <span class="filter-option-main"><span>Reflog 历史与安全撤销…</span><span class="filter-option-sub">误操作后回到任意 HEAD 状态</span></span>
    </button>
    <button class="filter-option" type="button" data-cmd="worktree">
      <span class="branch-ico">${icon('folder')}</span>
      <span class="filter-option-main"><span>Worktree / Hand 工作树管理…</span><span class="filter-option-sub">附加工作目录与分支</span></span>
    </button>
  </div>
  <div class="pop-foot">${icon('command')} 更多命令可用 <kbd>${shortcut('K')}</kbd> 打开命令面板</div>`;

export const renderMoreFiltersPopover = (currentPath: string | null, pickaxe: string): string => `
  <div class="pop-head">
    <span class="pop-title">更多筛选</span>
    <span class="pop-sub">按文件路径 / 代码变更</span>
  </div>
  <div class="filter-list">
    <button class="filter-option${currentPath ? ' active' : ''}" type="button" data-more-filter="path">
      <span class="branch-ico">${icon('file-search')}</span>
      <span class="filter-option-main">
        <span>按文件路径筛选…</span>
        <span class="filter-option-sub">${currentPath ? `当前：${esc(basenameOf(currentPath))}` : '只看涉及某个文件的提交'}</span>
      </span>
    </button>
    <button class="filter-option${pickaxe ? ' active' : ''}" type="button" data-more-filter="pickaxe">
      <span class="branch-ico">${icon('code')}</span>
      <span class="filter-option-main">
        <span>代码变更搜索（Pickaxe）…</span>
        <span class="filter-option-sub">${pickaxe ? `当前：${esc(pickaxe)}` : '查找新增 / 删除代码包含关键词的提交'}</span>
      </span>
    </button>
  </div>
  <div class="pop-foot">${icon('search')} 这两个条件较少使用，所以收在「更多筛选」中</div>`;

export const renderShelfStatPopover = (text: string): string => `
  <div class="pop-head">
    <span class="pop-title">补丁摘要</span>
    <span class="pop-sub">git apply --stat</span>
  </div>
  <pre class="statpre">${esc(text || '（没有统计）')}</pre>`;
