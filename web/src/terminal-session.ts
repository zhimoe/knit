// Terminal tab/session lifecycle. Kept independent of the renderer so both
// the loader (repo switches) and the terminal controller can use it.

import { api } from './api';
import { selectedRepo, state, type TermTab } from './state';
import {
  disposeAllTerminals,
  disposeTerminal,
  fitTerminal,
  focusTerminal,
  sendPendingInput,
  terminalSize,
  writeTerminal,
} from './terminal-xterm';

let tabSeq = 0;

export const activeTermTab = (): TermTab | null =>
  state.termTabs.find((tab) => tab.id === state.activeTermTab) ?? state.termTabs[0] ?? null;

export const findTermTabBySession = (sessionId: string): TermTab | null =>
  state.termTabs.find((tab) => tab.sessionId === sessionId) ?? null;

export function addTerminalTab(): TermTab {
  if (state.termTabs.length === 0) tabSeq = 0;
  tabSeq += 1;
  const tab: TermTab = {
    id: `t-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`,
    title: `终端 ${tabSeq}`,
    sessionId: null,
    ready: false,
  };
  state.termTabs.push(tab);
  state.activeTermTab = tab.id;
  return tab;
}

export function ensureTerminalTab(): TermTab {
  return activeTermTab() ?? addTerminalTab();
}

export function setActiveTerminalTab(tabId: string): void {
  if (!state.termTabs.some((tab) => tab.id === tabId)) return;
  state.activeTermTab = tabId;
  startTerminalSession(tabId);
  fitTerminal(tabId);
  focusTerminal(tabId);
}

export function startTerminalSession(tabId: string): void {
  const tab = state.termTabs.find((item) => item.id === tabId);
  const repo = selectedRepo();
  if (!tab || tab.sessionId || !repo) return;
  const sessionId = `sh-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`;
  tab.sessionId = sessionId;
  tab.ready = false;
  const { cols, rows } = terminalSize(tabId);
  focusTerminal(tabId);
  void api
    .termStart({ path: repo.path, sessionId, cols, rows })
    .catch((error) => {
      if (tab.sessionId === sessionId) {
        tab.sessionId = null;
        tab.ready = false;
        const msg = error instanceof Error ? error.message : String(error);
        writeTerminal(tabId, new TextEncoder().encode(`\r\n\x1b[31m[终端启动失败] ${msg}\x1b[0m\r\n`));
      }
    });
}

export function markTerminalReady(tabId: string): void {
  const tab = state.termTabs.find((item) => item.id === tabId);
  if (!tab) return;
  tab.ready = true;
  flushPendingInput(tabId);
}

export function markTerminalExited(tabId: string): void {
  const tab = state.termTabs.find((item) => item.id === tabId);
  if (!tab) return;
  tab.sessionId = null;
  tab.ready = false;
}

export function flushPendingInput(tabId: string): void {
  const tab = state.termTabs.find((item) => item.id === tabId);
  if (!tab?.sessionId || !tab.ready) return;
  sendPendingInput(tabId, tab.sessionId);
}

export async function closeTerminalTab(tabId: string): Promise<void> {
  const index = state.termTabs.findIndex((tab) => tab.id === tabId);
  if (index < 0) return;
  const tab = state.termTabs[index]!;
  const sessionId = tab.sessionId;
  disposeTerminal(tabId);
  state.termTabs.splice(index, 1);
  if (state.termTabs.length === 0) state.termOpen = false;
  if (state.activeTermTab === tabId) {
    state.activeTermTab = state.termTabs[Math.max(0, index - 1)]?.id ?? '';
  }
  if (sessionId) {
    await api.termStop(sessionId).catch(() => undefined);
  }
}

export async function stopAllTerminalSessions(): Promise<void> {
  const sessions: string[] = [];
  for (const tab of state.termTabs) {
    if (tab.sessionId) sessions.push(tab.sessionId);
    tab.sessionId = null;
    tab.ready = false;
  }
  await Promise.all(sessions.map((id) => api.termStop(id).catch(() => undefined)));
}

export async function resetTerminalTabs(): Promise<void> {
  // Detach old tabs before awaiting IPC so a later switch can create its own.
  const stopping = stopAllTerminalSessions();
  disposeAllTerminals();
  state.termTabs = [];
  state.activeTermTab = '';
  tabSeq = 0;
  await stopping;
}
