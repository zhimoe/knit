// Built-in terminal: host event bridge for PTY sessions.

import { installEventBridge, onEvent } from '../api';
import type { GitCommandEvent, RepoChangedEvent, TermDataEvent, TermExitEvent, TermStartedEvent } from '../types';
import { state, watchRefreshed } from '../state';
import {
  activeTermTab,
  findTermTabBySession,
  markTerminalExited,
  markTerminalReady,
  startTerminalSession,
} from '../terminal-session';
import {
  clearTerminal as clearXtermTab,
  decodeBase64,
  fitTerminal,
  focusTerminal,
  setTerminalInputStarter,
  writeTerminal,
} from '../terminal-xterm';
import {
  renderChangesArea,
  renderConsoleOnly,
  renderLogArea,
  renderViewBar,
} from '../render';
import { loadChanges, refreshStatus } from './loader';

export function clearActiveTerminal(): void {
  const tab = activeTermTab();
  if (tab) clearXtermTab(tab.id);
}

// --- host events ----------------------------------------------------------

export function installHostEvents(): void {
  installEventBridge();
  setTerminalInputStarter((tabId) => startTerminalSession(tabId));

  onEvent('repo:changed', (raw) => {
    const ev = raw as RepoChangedEvent;
    if (!ev?.path) return;
    const normEv = ev.path.replace(/\\/g, '/').replace(/\/+$/, '');
    const lowEv = normEv.toLowerCase();
    // Map a file/dir watch event to the deepest matching repository in state.repos.
    let matched: string | null = null;
    for (const r of state.repos) {
      const normRepo = r.path.replace(/\\/g, '/').replace(/\/+$/, '');
      const lowRepo = normRepo.toLowerCase();
      if (lowEv === lowRepo || lowEv.startsWith(`${lowRepo}/`)) {
        if (!matched || normRepo.length > matched.length) matched = r.path;
      }
    }
    if (!matched) return;
    const prev = watchRefreshed.get(matched) ?? 0;
    if (Date.now() - prev < 800) return;
    watchRefreshed.set(matched, Date.now());
    void refreshStatus([matched]);
    if (matched === state.selectedPath) {
      if (state.tab === 'changes' && state.selectedDiffLines.size > 0) return;
      void loadChanges().then(() => {
        if (state.tab === 'changes') renderChangesArea();
        else if (state.tab === 'log') {
          renderLogArea();
          renderViewBar();
        }
      });
    }
  });

  onEvent('git:command', (raw) => {
    const ev = raw as GitCommandEvent;
    if (!ev?.cmd) return;
    state.console.push(ev);
    if (state.console.length > 500) state.console.splice(0, state.console.length - 500);
    renderConsoleOnly();
  });

  onEvent('term:started', (raw) => {
    const ev = raw as TermStartedEvent;
    const tab = findTermTabBySession(ev.sessionId);
    if (!tab) return;
    markTerminalReady(tab.id);
    fitTerminal(tab.id);
    focusTerminal(tab.id);
  });

  onEvent('term:data', (raw) => {
    const ev = raw as TermDataEvent;
    if (!ev.data) return;
    const tab = findTermTabBySession(ev.sessionId);
    if (tab) writeTerminal(tab.id, decodeBase64(ev.data));
  });

  onEvent('term:exit', (raw) => {
    const ev = raw as TermExitEvent;
    const tab = findTermTabBySession(ev.sessionId);
    if (!tab) return;
    markTerminalExited(tab.id);
    const note = ev.error
      ? `\r\n\x1b[31m[终端启动失败] ${ev.error}\x1b[0m\r\n`
      : `\r\n\x1b[90m[终端已退出（code ${ev.code}）]\x1b[0m\r\n`;
    writeTerminal(tab.id, new TextEncoder().encode(note));
  });
}
