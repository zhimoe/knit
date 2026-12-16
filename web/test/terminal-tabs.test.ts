import { expect, spyOn, test } from 'bun:test';
import { api } from '../src/api';
import { state } from '../src/state';
import { addTerminalTab, closeTerminalTab, ensureTerminalTab } from '../src/terminal-session';

test('closing the last tab collapses the drawer before the shell stops', async () => {
  const stop = spyOn(api, 'termStop').mockResolvedValue({ ok: true });
  const saved = { termTabs: state.termTabs, activeTermTab: state.activeTermTab, termOpen: state.termOpen };
  try {
    state.termTabs = [];
    state.termOpen = true;
    const first = addTerminalTab();
    first.sessionId = 'first';
    const second = addTerminalTab();
    await closeTerminalTab(second.id);
    expect(state.termOpen).toBe(true);
    expect(state.activeTermTab).toBe(first.id);

    const closing = closeTerminalTab(first.id);
    expect(state.termOpen).toBe(false);
    expect(state.activeTermTab).toBe('');
    expect(state.termTabs).toHaveLength(0);

    state.termOpen = true;
    const reopened = ensureTerminalTab();
    await closing;
    expect(state.termOpen).toBe(true);
    expect(state.termTabs).toEqual([reopened]);
    expect(stop).toHaveBeenCalledWith('first');
  } finally {
    Object.assign(state, saved);
    stop.mockRestore();
  }
});
