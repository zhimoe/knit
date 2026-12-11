// Regression tests for line/hunk patch reconstruction (CRLF + no-EOL).
//
// Run with `bun test` from web/. These are intentionally end-to-end: every
// patch is applied with the real `git apply` against a temporary repository,
// which is the only way to catch byte-level newline mismatches.

import { describe, expect, test } from 'bun:test';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { buildHunkPatch, buildLinesPatch, lineSelectKey } from '../src/views/diff';
import type { DiffRow, FileEntry, Hunk } from '../src/types';

interface TestRepo {
  dir: string;
  git: (...args: string[]) => string;
  apply: (args: string[], patch: string) => void;
  close: () => void;
}

const makeRepo = (): TestRepo => {
  const dir = mkdtempSync(join(tmpdir(), 'knit-patch-'));
  const git = (...args: string[]): string =>
    execFileSync('git', ['-C', dir, ...args], { encoding: 'utf8' });
  git('init', '-q', '-b', 'main');
  git('config', 'user.name', 'knit-test');
  git('config', 'user.email', 'knit-test@example.com');
  git('config', 'core.autocrlf', 'false');
  return {
    dir,
    git,
    apply: (args, patch) => {
      execFileSync('git', ['-C', dir, ...args, '--whitespace=nowarn', '-'], {
        input: patch,
        encoding: 'utf8',
      });
    },
    close: () => rmSync(dir, { recursive: true, force: true }),
  };
};

const write = (repo: TestRepo, path: string, text: string): void => {
  writeFileSync(join(repo.dir, path), text);
};

const commit = (repo: TestRepo, message: string): void => {
  repo.git('add', '-A');
  repo.git('commit', '-q', '-m', message);
};

const file = (path: string, extra: Partial<FileEntry> = {}): FileEntry => ({
  path,
  status: 'M',
  group: 'unstaged',
  additions: 1,
  deletions: 1,
  ...extra,
});

const rows = (items: Array<[DiffRow['t'], string, Partial<DiffRow>?]>): DiffRow[] =>
  items.map(([t, text, extra]) => ({ t, text, ...extra }));

const hunk = (header: string, oldLines: number, newLines: number, body: DiffRow[]): Hunk => ({
  header,
  oldStart: 1,
  oldLines,
  newStart: 1,
  newLines,
  rows: body,
});

describe('patch reconstruction', () => {
  test('partial line staging keeps CRLF bytes', () => {
    const repo = makeRepo();
    try {
      write(repo, 'f.txt', 'line1\r\nline2\r\nline3\r\n');
      commit(repo, 'init');
      write(repo, 'f.txt', 'line1\r\nline2-mod\r\nline3\r\nline4-added\r\n');

      const body = rows([
        ['ctx', 'line1', { oldNo: 1, newNo: 1, cr: true }],
        ['del', 'line2', { oldNo: 2, cr: true }],
        ['add', 'line2-mod', { newNo: 2, cr: true }],
        ['ctx', 'line3', { oldNo: 3, newNo: 3, cr: true }],
        ['add', 'line4-added', { newNo: 4, cr: true }],
      ]);
      const patch = buildLinesPatch(
        file('f.txt'),
        hunk('@@ -1,3 +1,4 @@', 3, 4, body),
        0,
        new Set([lineSelectKey(0, 4)]),
        'stage',
      );
      repo.apply(['apply', '--cached'], patch);
      expect(repo.git('show', ':f.txt')).toBe('line1\r\nline2\r\nline3\r\nline4-added\r\n');
      // The unstaged view keeps the line-2 edit only.
      expect(repo.git('diff', '--numstat')).toContain('1\t1\tf.txt');
    } finally {
      repo.close();
    }
  });

  test('staging a hunk of a no-final-newline file preserves the missing newline', () => {
    const repo = makeRepo();
    try {
      write(repo, 'n.txt', 'a\nb');
      commit(repo, 'init');
      write(repo, 'n.txt', 'a\nB');

      const body = rows([
        ['ctx', 'a', { oldNo: 1, newNo: 1 }],
        ['del', 'b', { oldNo: 2, noEol: true }],
        ['add', 'B', { newNo: 2, noEol: true }],
      ]);
      const patch = buildHunkPatch(file('n.txt'), hunk('@@ -1,2 +1,2 @@', 2, 2, body));
      repo.apply(['apply', '--cached'], patch);
      expect(repo.git('show', ':n.txt')).toBe('a\nB');
      expect(repo.git('diff', '--cached', '--numstat').trim()).toBe('1\t1\tn.txt');
    } finally {
      repo.close();
    }
  });

  test('untracked no-EOL file is staged byte-for-byte via hunk staging', () => {
    const repo = makeRepo();
    try {
      write(repo, 'keep.txt', 'x\n');
      commit(repo, 'init');
      write(repo, 'new.txt', 'alpha\nbeta');

      const body = rows([
        ['add', 'alpha', { newNo: 1 }],
        ['add', 'beta', { newNo: 2, noEol: true }],
      ]);
      const patch = buildHunkPatch(
        file('new.txt', { status: 'A', untracked: true, deletions: 0 }),
        hunk('@@ -0,0 +1,2 @@', 0, 2, body),
      );
      repo.apply(['apply', '--cached'], patch);
      expect(repo.git('show', ':new.txt')).toBe('alpha\nbeta');
      expect(repo.git('status', '--porcelain').replace(/\r\n/g, '\n')).toBe('A  new.txt\n');
    } finally {
      repo.close();
    }
  });

  test('partial unstage keeps CRLF in the remaining index lines', () => {
    const repo = makeRepo();
    try {
      write(repo, 'f.txt', 'line1\r\nline2\r\n');
      commit(repo, 'init');
      write(repo, 'f.txt', 'line1\r\nline2-mod\r\nline3\r\n');
      repo.git('add', 'f.txt');

      const body = rows([
        ['ctx', 'line1', { oldNo: 1, newNo: 1, cr: true }],
        ['del', 'line2', { oldNo: 2, cr: true }],
        ['add', 'line2-mod', { newNo: 2, cr: true }],
        ['add', 'line3', { newNo: 3, cr: true }],
      ]);
      const patch = buildLinesPatch(
        file('f.txt', { group: 'staged', additions: 2, deletions: 1 }),
        hunk('@@ -1,2 +1,3 @@', 2, 3, body),
        0,
        new Set([lineSelectKey(0, 3)]),
        'unstage',
      );
      repo.apply(['apply', '--cached', '--reverse'], patch);
      expect(repo.git('show', ':f.txt')).toBe('line1\r\nline2-mod\r\n');
    } finally {
      repo.close();
    }
  });

  test('partial unstage reverses only the selected line', () => {
    const repo = makeRepo();
    try {
      write(repo, 'f.txt', 'one\ntwo\n');
      commit(repo, 'init');
      write(repo, 'f.txt', 'one\ntwo\nthree\n');
      repo.git('add', 'f.txt');

      const body = rows([
        ['ctx', 'one', { oldNo: 1, newNo: 1 }],
        ['ctx', 'two', { oldNo: 2, newNo: 2 }],
        ['add', 'three', { newNo: 3 }],
      ]);
      const patch = buildLinesPatch(
        file('f.txt', { group: 'staged', additions: 1, deletions: 0 }),
        hunk('@@ -1,2 +1,3 @@', 2, 3, body),
        0,
        new Set([lineSelectKey(0, 2)]),
        'unstage',
      );
      repo.apply(['apply', '--cached', '--reverse'], patch);
      expect(repo.git('diff', '--cached', '--name-only').trim()).toBe('');
      expect(readFileSync(join(repo.dir, 'f.txt'), 'utf8')).toBe('one\ntwo\nthree\n');
    } finally {
      repo.close();
    }
  });

  test('discarding a selected added line removes only that line from the worktree', () => {
    const repo = makeRepo();
    try {
      write(repo, 'f.txt', 'one\ntwo\n');
      commit(repo, 'init');
      write(repo, 'f.txt', 'one\ntwo\nthree\n');

      const body = rows([
        ['ctx', 'one', { oldNo: 1, newNo: 1 }],
        ['ctx', 'two', { oldNo: 2, newNo: 2 }],
        ['add', 'three', { newNo: 3 }],
      ]);
      const patch = buildLinesPatch(
        file('f.txt', { additions: 1, deletions: 0 }),
        hunk('@@ -1,2 +1,3 @@', 2, 3, body),
        0,
        new Set([lineSelectKey(0, 2)]),
        'discard',
      );
      repo.apply(['apply', '--reverse'], patch);
      expect(readFileSync(join(repo.dir, 'f.txt'), 'utf8')).toBe('one\ntwo\n');
    } finally {
      repo.close();
    }
  });
});
