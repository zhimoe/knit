// Toast notifications, anchored popovers, and Porcelain/Slate theme switching.

import { api } from './api';
import { icon } from './views/icons';
import { esc } from './views/util';
import { lsGet, lsSet, state } from './state';
import { applyTerminalTheme } from './terminal-xterm';

let toastTimer = 0;
export function toast(message: string, tone: 'info' | 'success' | 'error' = 'info'): void {
  const root = document.getElementById('toastRoot');
  if (!root) return;
  const ic = tone === 'success' ? 'check' : tone === 'error' ? 'x' : 'sparkles';
  root.innerHTML = `<div class="toast ${tone}"><span class="toast-icon">${icon(ic)}</span><span class="toast-text">${esc(message)}</span></div>`;
  window.clearTimeout(toastTimer);
  toastTimer = window.setTimeout(() => {
    if (root) root.innerHTML = '';
  }, tone === 'error' ? 4800 : 2800);
}


// --- popovers -------------------------------------------------------------

export function closePopover(): void {
  state.popover = null;
  const root = document.getElementById('popoverRoot');
  if (root) root.innerHTML = '';
}

export function showPopover(anchor: HTMLElement, key: string, html: string, width = 290, align: 'left' | 'right' = 'left'): void {
  if (state.popover && state.popover.key === key) {
    closePopover();
    return;
  }
  state.popover = { key, anchor };
  const root = document.getElementById('popoverRoot');
  if (!root) return;
  const rect = anchor.getBoundingClientRect();
  const pop = document.createElement('div');
  pop.className = 'popover';
  pop.style.width = `${width}px`;
  pop.innerHTML = html;
  root.innerHTML = '';
  root.appendChild(pop);

  const popRect = pop.getBoundingClientRect();
  let left = align === 'right' ? rect.right - popRect.width : rect.left;
  left = Math.max(8, Math.min(window.innerWidth - popRect.width - 8, left));
  let top = rect.bottom + 6;
  if (top + popRect.height > window.innerHeight - 10) {
    top = Math.max(8, rect.top - popRect.height - 6);
  }
  pop.style.left = `${left}px`;
  pop.style.top = `${top}px`;

  const cmdInput = pop.querySelector<HTMLInputElement>('#cmdPaletteInput');
  if (cmdInput) {
    const first = pop.querySelector<HTMLButtonElement>('[data-cmd]:not([disabled])');
    if (first) first.classList.add('active');
    cmdInput.focus();
  }
}


export function applyTheme(theme: 'light' | 'dark'): void {
  document.documentElement.dataset.theme = theme;
  lsSet('knit.theme', theme);
  applyTerminalTheme();
  const btn = document.getElementById('themeToggleBtn');
  if (btn) {
    const isDark = theme === 'dark';
    btn.innerHTML = icon(isDark ? 'sun' : 'moon');
    btn.title = isDark ? '切换到浅色主题（Porcelain）' : '切换到深色主题（Slate）';
    btn.setAttribute('aria-label', btn.title);
  }
  void api.setTheme(theme === 'dark');
}

export function initTheme(): void {
  const saved = lsGet('knit.theme') ?? 'light';
  applyTheme(saved === 'dark' ? 'dark' : 'light');
}
