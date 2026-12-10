import type { Commit, Repo } from '../types';
import { icon, shortPath } from './icons';
import { esc, TERM_MOD } from './util';

export interface TermLine {
  cls: '' | 'p' | 'ok' | 'dim' | 'warn' | 'err';
  text: string;
}

export interface TerminalDrawerState {
  open: boolean;
  repo: Repo | null;
  commit: Commit | null;
  running: boolean;
  lines: TermLine[];
}

function renderMessage(line: TermLine): string {
  let cls = 't-out';
  let prefix = '';
  if (line.cls === 'p') {
    cls = 't-cmd';
    prefix = '❯';
  } else if (line.cls === 'ok' || line.cls === 'dim' || line.cls === 'warn') {
    cls = 't-system';
    prefix = '▍';
  } else if (line.cls === 'err') {
    cls = 't-system';
    prefix = '✕';
  }
  const style =
    line.cls === 'err' ? ' style="color:var(--red)"' : line.cls === 'warn' ? ' style="color:var(--orange)"' : '';
  return `<div class="t-message"><div class="t-line ${cls}"${style}><span class="t-prefix">${prefix}</span><span>${esc(
    line.text,
  )}</span></div></div>`;
}

export function renderTerminalPanel(state: TerminalDrawerState): { className: string; html: string } {
  const { repo, commit, open, running, lines } = state;
  const terminalTab = `<button class="term-tab active" type="button" data-action="open-terminal" title="内置终端">
    ${icon('terminal')}<span>终端</span>
  </button>`;

  if (!repo) {
    return {
      className: 'terminal collapsed',
      html: `<div class="term-head"><div class="term-tabs">${terminalTab}</div><span class="term-collapsed-hint">没有选中的仓库</span></div>`,
    };
  }

  const ctxLabel = commit
    ? `@ ${commit.shortHash} · ${repo.branch ?? 'detached'}`
    : `${repo.name} · ${repo.branch ?? 'detached'}`;
  const placeholder = running ? '输入命令回车执行…' : '输入命令回车自动启动终端…';

  const body = open
    ? `
    <div class="term-body">
      <div class="term-scroll" id="termBody">
        ${
          lines.length
            ? lines.map(renderMessage).join('')
            : '<div class="t-line t-out"><span class="t-prefix"></span><span>终端已就绪 · 输入命令回车执行。</span></div>'
        }
      </div>
      <div class="term-input-row">
        <span class="term-prompt">${icon('chevron-right')}</span>
        <input class="term-input" id="termInput" type="text" autocomplete="off" spellcheck="false"
          placeholder="${esc(placeholder)}">
        <span class="term-hint">↵ 执行</span>
        <button class="term-send" type="button" data-action="term-send" title="发送">${icon('send')}</button>
      </div>
    </div>`
    : `
    <div class="term-body">
      <div class="term-collapsed-hint">${esc(ctxLabel)}</div>
    </div>`;

  const html = `
    <div class="term-head">
      <div class="term-tabs">${terminalTab}</div>
      <div class="term-actions">
        <span class="term-ctx" title="${esc(shortPath(repo.path))}">
          ${icon('terminal')}<span>${esc(ctxLabel)}</span>
        </span>
        <button class="term-icon-btn" type="button" id="termClear" title="清屏 / 重置终端">${icon('refresh')}</button>
        <button class="term-icon-btn" type="button" data-action="toggle-terminal" title="${open ? `收起终端（${TERM_MOD}J）` : `展开终端（${TERM_MOD}J）`}">
          ${icon(open ? 'chevron-down' : 'chevron-up')}
        </button>
      </div>
    </div>
    ${body}`;

  return { className: `terminal ${open ? 'open' : 'collapsed'}`, html };
}
