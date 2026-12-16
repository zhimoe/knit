import { expect, test } from 'bun:test';
import { discardPlan, discardSummary } from '../src/discard';
import { renderDiscardModal } from '../src/views/changes';
import type { FileEntry, Repo } from '../src/types';

const repo = { head: '1234567', name: 'demo', branch: 'main' } as Repo;
const tracked: FileEntry = { path: 'a', status: 'M', group: 'unstaged', additions: 1, deletions: 0 };
const loose = { ...tracked, path: '<local>', untracked: true };

test('mixed discard explicitly separates direct deletion from snapshots', () => {
  const plan = discardPlan(repo.head, [tracked, loose, tracked]);
  expect(plan).toEqual({ paths: ['a', '<local>'], snapshots: ['a'], directDeletes: ['<local>'] });
  const summary = discardSummary(plan.snapshots, plan.directDeletes);
  expect(summary).toContain('快照并还原 a');
  expect(summary).toContain('直接删除 <local>（无快照）');
  const html = renderDiscardModal(repo, [tracked, loose]);
  expect(html).toContain('1 个路径直接删除');
  expect(html).toContain('&lt;local&gt;');
  expect(html).not.toContain('<local>');
});

test('unborn HEAD and long lists disclose every deletion', () => {
  const targets = Array.from({ length: 12 }, (_, i) => ({ ...tracked, path: 'file-' + i }));
  const html = renderDiscardModal({ ...repo, head: '' }, targets);
  expect(html).toContain('无法创建快照');
  expect(html).toContain('file-11');
  expect(discardPlan('', targets).snapshots).toEqual([]);
});

test('rename sends both paths only once', () => {
  expect(discardPlan(repo.head, [{ ...tracked, oldPath: 'old' }, tracked]).snapshots).toEqual(['old', 'a']);
});
