import { test, expect, spyOn } from 'bun:test';
import { api } from '../src/api';
import { repoLoad, state } from '../src/state';
import { addTerminalTab, resetTerminalTabs } from '../src/terminal-session';
import { loadShelf, refreshRebaseState } from '../src/controllers/loader';
import type { Repo } from '../src/types';

test('late shelf and rebase results do not overwrite the next repository', async () => {
  const shelf = spyOn(api, 'shelfList').mockResolvedValue([]);
  const rebase = spyOn(api, 'rebaseState').mockRejectedValue(new Error('old repo'));
  try {
    state.repos = [{ path: 'old' }, { path: 'new' }] as Repo[];
    state.selectedPath = 'old';
    const requests = [loadShelf(), refreshRebaseState()];
    repoLoad.token++;
    state.selectedPath = 'new';
    state.shelf = [{ name: 'new' }] as typeof state.shelf;
    state.rebaseState = { inProgress: true } as typeof state.rebaseState;
    await Promise.all(requests);
    expect(state.shelf[0]?.name).toBe('new');
    expect(state.rebaseState?.inProgress).toBe(true);
  } finally {
    shelf.mockRestore();
    rebase.mockRestore();
  }
});

test('a delayed terminal stop cannot clear tabs created by a later switch', async () => {
  const stop = spyOn(api, 'termStop').mockResolvedValue({ ok: true });
  try {
    addTerminalTab().sessionId = 'old';
    const pending = resetTerminalTabs();
    const current = addTerminalTab();
    await pending;
    expect(stop).toHaveBeenCalledWith('old');
    expect(state.termTabs).toEqual([current]);
    expect(state.activeTermTab).toBe(current.id);
  } finally {
    stop.mockRestore();
  }
});
