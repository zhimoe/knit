// Front-end build: bun bundles TypeScript and concatenates cascade-ordered CSS
// modules so nimi's FileServer can serve `web/dist` as `nimi://app/`.
//
//   bun run build.mjs            # one-shot (minified)
//   bun run build.mjs --watch    # rebuild on change; pair with KNIT_DEV=1

import { watch } from 'node:fs';

const watching = process.argv.includes('--watch');

const STYLE_MODULES = [
  'node_modules/@xterm/xterm/css/xterm.css',
  'src/styles/01-base-shell-sidebar.css',
  'src/styles/02-details-modals-terminal.css',
  'src/styles/03-workspace-views.css',
  'src/styles/04-git-features.css',
  'src/styles/05-porcelain-theme.css',
  'src/styles/06-v04-features.css',
];

async function build() {
  const started = performance.now();
  const result = await Bun.build({
    entrypoints: ['src/main.ts'],
    outdir: 'dist',
    target: 'browser',
    format: 'iife',           // plain script: also works from file:// in the harness
    minify: !watching,
    sourcemap: watching ? 'inline' : 'none',
  });
  if (!result.success) {
    for (const log of result.logs) console.error(log);
    process.exitCode = 1;
    return;
  }
  await Bun.write('dist/index.html', Bun.file('index.html'));
  const cssParts = await Promise.all(STYLE_MODULES.map((p) => Bun.file(p).text()));
  await Bun.write('dist/styles/app.css', cssParts.join(''));
  console.log(`✓ dist (${Math.round(performance.now() - started)} ms)`);
}

await build();

if (watching) {
  let timer;
  const trigger = () => {
    clearTimeout(timer);
    timer = setTimeout(() => {
      build().catch((error) => console.error(error));
    }, 80);
  };
  for (const path of ['src', 'index.html']) {
    watch(path, { recursive: true }, trigger);
  }
  console.log('… watching src/ (set KNIT_DEV=1 so the app reloads itself)');
}
