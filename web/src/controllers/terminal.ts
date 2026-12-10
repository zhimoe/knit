// Terminal drawer sessions and real-time host event bridge.

import { api, installEventBridge, onEvent } from '../api';
import type { GitCommandEvent, RepoChangedEvent, TermExitEvent, TermOutputEvent, TermStartedEvent } from '../types';
import type { TermLine } from '../views/terminal';
import { shortPath } from '../views/icons';
import { stripAnsi } from '../views/util';
import { selectedRepo, state, watchRefreshed } from '../state';
import {
  renderChangesArea,
  renderConsoleOnly,
  renderLogArea,
  renderTerminalOnly,
  renderViewBar,
  report,
} from '../render';
import { loadChanges, refreshStatus } from './loader';

export function pushTermLine(cls: TermLine['cls'], text: string): void {
  state.termLines.push({ cls, text });
  if (state.termLines.length > 400) state.termLines.splice(0, state.termLines.length - 400);
  renderTerminalOnly();
}

export async function startShellSession(): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  if (state.termSession) return;
  const sessionId = `sh-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`;
  state.termSession = sessionId;
  state.termPartial = '';
  state.termOpen = true;
  pushTermLine('dim', `启动终端 · ${shortPath(repo.path)}`);
  renderTerminalOnly(true);

  void api
    .termStart({ path: repo.path, sessionId })
    .catch((error) => {
      if (state.termSession === sessionId) {
        state.termSession = null;
        pushTermLine('err', `终端启动失败：${error instanceof Error ? error.message : String(error)}`);
      }
    });
}

export async function sendTerminalInput(): Promise<void> {
  const input = document.getElementById('termInput') as HTMLInputElement | null;
  if (!input) return;
  const text = input.value;
  if (!text.trim()) return;
  input.value = '';

  // Keep the transcript ordered: finish a prompt-like partial line before
  // printing the command the user just typed.
  if (state.termPartial) {
    pushTermLine('', state.termPartial);
    state.termPartial = '';
  }

  pushTermLine('p', text);
  if (!state.termSession) {
    state.pendingWrites.push(`${text}\n`);
    await startShellSession();
    return;
  }
  await api.termWrite(state.termSession, `${text}\n`).catch(report);
}

// --- host events ----------------------------------------------------------

export function installHostEvents(): void {
  installEventBridge();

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
    if (ev.sessionId !== state.termSession) return;
    if (state.pendingWrites.length) {
      const queued = state.pendingWrites.splice(0);
      for (const chunk of queued) {
        void api.termWrite(ev.sessionId, chunk).catch(() => undefined);
      }
    }
  });

  onEvent('term:output', (raw) => {
    const ev = raw as TermOutputEvent;
    if (ev.sessionId !== state.termSession) return;
    const chunk = ev.chunk ?? '';
    if (!chunk) return;
    // The host may flush a partial line on its 80 ms timer. Keep the trailing
    // fragment until the next chunk so a multi-byte/partial line is rendered
    // once instead of being split into several fake lines. Strip ANSI after
    // joining the partial so an escape sequence split across chunks is still
    // removed.
    const text = stripAnsi(state.termPartial + chunk);
    const lines = text.replace(/\r/g, '').split('\n');
    state.termPartial = lines.pop() ?? '';
    const ready = lines.filter((line) => line.length > 0);
    if (ready.length) pushTermLine(ev.stream === 'err' ? 'err' : '', ready.join('\n'));
  });

  onEvent('term:exit', (raw) => {
    const ev = raw as TermExitEvent;
    if (ev.sessionId !== state.termSession) return;
    state.termSession = null;
    if (state.termPartial) {
      pushTermLine(ev.code === 0 ? '' : 'err', state.termPartial);
      state.termPartial = '';
    }
    pushTermLine('dim', ev.error ? `终端已退出：${ev.error}` : `终端已退出（code ${ev.code}）`);
  });
}
