import type { Repo } from '../types';
import type { TermTab } from '../state';
import { icon, shortPath } from './icons';
import { esc, TERM_MOD } from './util';

export function renderTerminalNoRepo(): string {
  return `<div class="term-head term-head-collapsed">
    <div class="term-tabs">
      <span class="term-tab active">${icon('terminal')}<span>终端</span></span>
    </div>
    <span class="term-collapsed-hint">没有选中的仓库</span>
  </div>`;
}

export function renderTerminalHeader(
  repo: Repo,
  open: boolean,
  tabs: TermTab[],
  activeId: string,
): string {
  if (!open) {
    const label = tabs.length ? `终端 (${tabs.length})` : '终端';
    return `<div class="term-head term-head-collapsed">
      <div class="term-tabs">
        <button class="term-tab" type="button" data-action="open-terminal" title="展开终端（${TERM_MOD}J）">
          ${icon('terminal')}<span>${label}</span>
        </button>
      </div>
      <div class="term-actions">
        <span class="term-shortcut" title="切换终端快捷键"><kbd>${TERM_MOD}J</kbd></span>
        <button class="term-icon-btn" type="button" data-action="toggle-terminal" title="展开终端（${TERM_MOD}J）">${icon('chevron-up')}</button>
      </div>
    </div>`;
  }
  const tabHtml = tabs
    .map((tab) => {
      const active = tab.id === activeId;
      return `<span class="term-tab-wrap${active ? ' active' : ''}">
        <button class="term-tab${active ? ' active' : ''}" type="button" data-term-tab="${esc(tab.id)}" title="${esc(tab.title)}">
          ${icon('terminal')}<span>${esc(tab.title)}</span>
        </button>
        <button class="term-tab-close" type="button" data-term-close="${esc(tab.id)}" title="关闭 ${esc(tab.title)}">${icon('x')}</button>
      </span>`;
    })
    .join('');
  const launcher = tabs.length
    ? ''
    : `<button class="term-tab" type="button" data-action="open-terminal" title="打开终端">
        ${icon('terminal')}<span>终端</span>
      </button>`;
  const ctxLabel = `${repo.name} · ${repo.branch ?? 'detached'}`;
  return `<div class="term-head">
    <div class="term-tabs">
      ${tabHtml}${launcher}
      <button class="term-tab-add" type="button" data-action="new-terminal" title="新建终端">${icon('plus')}</button>
    </div>
    <div class="term-actions">
      <span class="term-ctx" title="终端启动目录：${esc(shortPath(repo.path))}（选择仓库根目录）">
        ${icon('terminal')}<span>${esc(ctxLabel)}</span>
      </span>
      ${
        tabs.length
          ? `<button class="term-icon-btn" type="button" data-action="clear-terminal" title="清屏（只清空终端显示，不结束会话）">${icon('eraser')}</button>`
          : ''
      }
      <button class="term-icon-btn" type="button" data-action="toggle-terminal" title="收起终端（${TERM_MOD}J）">
        ${icon('chevron-down')}
      </button>
    </div>
  </div>`;
}

export function renderTerminalBody(): string {
  return `<div class="term-body">
    <div class="term-empty" id="termEmpty" hidden>
      <span>${icon('terminal')}</span>
      <span>没有打开的终端</span>
      <button class="btn" type="button" data-action="new-terminal">新建终端</button>
    </div>
    <div class="term-panes" id="termBody"></div>
  </div>`;
}
