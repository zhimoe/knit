import { expect, test } from 'bun:test';
import { api } from '../src/api';

test('frontend IPC methods exist in the generated host bindings', async () => {
  const source = await Bun.file(new URL('../src/api.ts', import.meta.url)).text();
  const generated = await Bun.file(new URL('../src/nimi-generated.ts', import.meta.url)).text();
  const calls = new Set([...source.matchAll(/['"]([A-Z]\w+\.\w+)['"]/g)].map((m) => m[1]));
  const bindings = new Set([...generated.matchAll(/call\("([^"]+)"/g)].map((m) => m[1]));
  expect(calls.has('Shell.bootFailed')).toBe(true);
  expect([...calls].filter((name) => !bindings.has(name))).toEqual([]);
});

test('discard IPC identifies the repository and the exact direct deletion set', async () => {
  const original = globalThis.window;
  let request;
  globalThis.window = { nimi: { call(method: string, args: string) {
    request = { method, ...JSON.parse(args) };
    return { ok: true, data: { ok: true } };
  } } } as unknown as Window & typeof globalThis;
  try {
    await api.discard('/repo', ['a', 'b'], ['b']);
    expect(request).toEqual({ method: 'Stage.discard', path: '/repo', files: ['a', 'b'], directDeletes: ['b'] });
  } finally {
    if (original) globalThis.window = original;
    else Reflect.deleteProperty(globalThis, 'window');
  }
});
