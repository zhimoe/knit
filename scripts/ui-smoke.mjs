#!/usr/bin/env node
// Knit UI 冒烟测试：用真实 headless Chrome/Edge 驱动 web/test/harness.html，
// 点过首屏、仓库切换、Log 筛选与全页 Diff、Changes、冲突合并、命令面板、
// 设置/分支/Reflog/Worktree/Rebase 弹窗、终端、主题与窄屏布局，断言页面
// 没有脚本错误、未实现 IPC 调用或错误 Toast。
//
//   node scripts/ui-smoke.mjs                       # 自动构建前端后运行
//   node scripts/ui-smoke.mjs --no-build            # 复用已有 web/dist
//   node scripts/ui-smoke.mjs --shots /tmp/shots    # 额外保存各步截图
//   node scripts/ui-smoke.mjs --headed              # 调试时显示浏览器窗口
//   CHROME_PATH=/path/to/chrome node scripts/ui-smoke.mjs
//
// 依赖：Bun（构建前端）与本机 Chrome / Edge / Chromium；不需要 npm 依赖。

import { spawn, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const repo = resolve(here, '..');
const argv = process.argv.slice(2);

const flag = (name) => argv.includes(`--${name}`);
const arg = (name, fallback) => {
  const index = argv.indexOf(`--${name}`);
  return index >= 0 && index + 1 < argv.length ? argv[index + 1] : fallback;
};

const targetPath = resolve(repo, arg('target', 'web/test/harness.html'));
const size = arg('size', '1440,900').split(',').map((value) => Number(value.trim()));
const viewportWidth = size[0] || 1440;
const viewportHeight = size[1] || 900;
const shotsDir = arg('shots', '');
const headed = flag('headed');
const noBuild = flag('no-build');

const sleep = (ms) => new Promise((done) => setTimeout(done, ms));
const norm = (value) => String(value ?? '').replace(/\s+/g, ' ').trim();

function findChrome() {
  const candidates = [
    process.env.CHROME_PATH,
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
    '/Applications/Chromium.app/Contents/MacOS/Chromium',
    '/usr/bin/google-chrome',
    '/usr/bin/google-chrome-stable',
    '/opt/google/chrome/google-chrome',
    '/opt/google/chrome/chrome',
    '/usr/bin/microsoft-edge',
    '/usr/bin/chromium',
    '/usr/bin/chromium-browser',
    '/snap/bin/chromium',
    'C:/Program Files/Google/Chrome/Application/chrome.exe',
    'C:/Program Files (x86)/Google/Chrome/Application/chrome.exe',
    'C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe',
    'C:/Program Files/Microsoft/Edge/Application/msedge.exe',
  ].filter(Boolean);
  return candidates.find((path) => existsSync(path));
}

function buildFrontend() {
  if (noBuild) return;
  const bun = process.env.BUN_PATH || 'bun';
  const result = spawnSync(bun, ['run', 'build'], {
    cwd: join(repo, 'web'),
    encoding: 'utf8',
    shell: process.platform === 'win32',
  });
  if (result.error || result.status !== 0) {
    process.stderr.write(result.stdout || '');
    process.stderr.write(result.stderr || '');
    throw new Error(`前端构建失败（请确认已安装 Bun，并可手动运行 cd web && bun run build）`);
  }
}

async function launchChrome(chromePath, width, height) {
  const profile = mkdtempSync(join(tmpdir(), 'knit-ui-smoke-'));
  const args = [
    ...(headed ? [] : ['--headless=new']),
    '--disable-gpu',
    '--disable-dev-shm-usage',
    '--hide-scrollbars',
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-extensions',
    '--disable-background-networking',
    '--disable-sync',
    '--disable-features=Translate,MediaRouter',
    '--mute-audio',
    ...(process.env.CI === 'true' || process.getuid?.() === 0 || flag('no-sandbox')
      ? ['--no-sandbox', '--disable-setuid-sandbox']
      : []),
    '--remote-debugging-port=0',
    `--user-data-dir=${profile}`,
    `--window-size=${width},${height}`,
    'about:blank',
  ];
  const child = spawn(chromePath, args, { stdio: ['ignore', 'ignore', 'pipe'] });
  let stderr = '';
  child.stderr.setEncoding('utf8');
  child.stderr.on('data', (chunk) => {
    stderr += chunk;
  });
  const exited = new Promise((done) => child.once('exit', (code, signal) => done({ code, signal })));

  const deadline = Date.now() + 15000;
  let port = 0;
  while (Date.now() < deadline) {
    const match = stderr.match(/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)\//);
    if (match) {
      port = Number(match[1]);
      break;
    }
    if (child.exitCode !== null) {
      throw new Error(`浏览器提前退出（code=${child.exitCode}）：${stderr.trim().split('\n').slice(-4).join(' | ')}`);
    }
    await sleep(50);
  }
  if (!port) {
    child.kill('SIGKILL');
    throw new Error(`浏览器未在 15 秒内开启 DevTools 端口：${stderr.trim().split('\n').slice(-4).join(' | ')}`);
  }

  let page = null;
  for (let attempt = 0; attempt < 50 && !page; attempt += 1) {
    try {
      const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
      page = targets.find((item) => item.type === 'page' && item.webSocketDebuggerUrl) ?? null;
    } catch {
      /* DevTools HTTP 端点可能稍后才就绪 */
    }
    if (!page) await sleep(100);
  }
  if (!page) {
    child.kill('SIGKILL');
    throw new Error('未找到可调试的浏览器页面目标');
  }

  return {
    child,
    page,
    async close() {
      try {
        child.kill('SIGKILL');
      } catch {
        /* 已退出 */
      }
      await Promise.race([exited, sleep(2000)]);
      await sleep(50);
      try {
        rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 60 });
      } catch {
        /* 临时目录清理失败不影响结果 */
      }
    },
  };
}

// 在页面脚本运行前挂上诊断钩子：记录 reportError/jsError、页面异常与 IPC 调用。
const INSTRUMENT = String.raw`
(() => {
  const state = { jsErrors: [], calls: [], pageErrors: [] };
  window.__knitSmoke = state;
  window.addEventListener('error', (event) => {
    state.pageErrors.push('error: ' + String(event.message || event.error));
  });
  window.addEventListener('unhandledrejection', (event) => {
    state.pageErrors.push('unhandledrejection: ' + String(event.reason));
  });
  const wrapBridge = (bridge) => {
    if (!bridge || bridge.__knitSmokeWrapped) return bridge;
    if (typeof bridge.call === 'function') {
      const origCall = bridge.call.bind(bridge);
      bridge.call = function (method, ...args) {
        if (state.calls.length < 4000) {
          state.calls.push({ method, arg: typeof args[0] === 'string' ? args[0] : '' });
        }
        return origCall(method, ...args);
      };
    }
    if (typeof bridge.reportError === 'function') {
      const origReport = bridge.reportError.bind(bridge);
      bridge.reportError = function (message) {
        state.jsErrors.push(String(message));
        return origReport(message);
      };
    }
    bridge.__knitSmokeWrapped = true;
    return bridge;
  };
  Object.defineProperty(window, 'nimi', {
    configurable: true,
    get() { return undefined; },
    set(value) {
      Object.defineProperty(window, 'nimi', {
        configurable: true,
        enumerable: true,
        writable: true,
        value: wrapBridge(value),
      });
    },
  });
})();
`;

class Cdp {
  constructor(ws) {
    this.ws = ws;
    this.nextId = 0;
    this.pending = new Map();
    this.handlers = new Map();
    this.errors = [];
    ws.addEventListener('message', (event) => {
      const raw = typeof event.data === 'string' ? event.data : String(event.data);
      let message;
      try {
        message = JSON.parse(raw);
      } catch {
        return;
      }
      if (message.id) {
        const pending = this.pending.get(message.id);
        if (!pending) return;
        this.pending.delete(message.id);
        if (message.error) pending.reject(new Error(`${pending.method}: ${message.error.message}`));
        else pending.resolve(message.result ?? {});
        return;
      }
      const params = message.params ?? {};
      if (message.method === 'Runtime.exceptionThrown') {
        const details = params.exceptionDetails ?? {};
        this.errors.push(details.exception?.description || details.text || 'Runtime exception');
      } else if (message.method === 'Runtime.consoleAPICalled' && params.type === 'error') {
        const text = (params.args ?? [])
          .map((item) => (item.value !== undefined ? String(item.value) : item.description || item.type || ''))
          .join(' ');
        this.errors.push(text || 'console.error');
      } else if (message.method === 'Log.entryAdded' && params.entry?.level === 'error') {
        const entry = params.entry;
        this.errors.push(`${entry.source || 'log'}: ${entry.text}${entry.url ? ` (${entry.url})` : ''}`);
      }
      const listeners = this.handlers.get(message.method);
      if (listeners) for (const listener of [...listeners]) listener(params);
    });
  }

  send(method, params = {}) {
    return new Promise((resolvePromise, rejectPromise) => {
      const id = ++this.nextId;
      this.pending.set(id, { method, resolve: resolvePromise, reject: rejectPromise });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }

  on(method, listener) {
    const list = this.handlers.get(method) ?? [];
    list.push(listener);
    this.handlers.set(method, list);
  }
}

function createDriver(cdp, options) {
  const evaluate = async (expression) => {
    const response = await cdp.send('Runtime.evaluate', {
      expression,
      returnByValue: true,
      awaitPromise: true,
      userGesture: true,
    });
    if (response.exceptionDetails) {
      const description = response.exceptionDetails.exception?.description || response.exceptionDetails.text;
      throw new Error(`页面表达式执行失败：${description}`);
    }
    return response.result?.value;
  };

  const waitFor = async (expression, label, timeout = 4000) => {
    const started = Date.now();
    let lastError = '';
    while (Date.now() - started < timeout) {
      try {
        const value = await evaluate(expression);
        if (value) return value;
      } catch (error) {
        lastError = error.message;
      }
      await sleep(35);
    }
    throw new Error(`等待超时（${label}）${lastError ? `：${lastError}` : ''}`);
  };

  const countOf = (selector) =>
    evaluate(`document.querySelectorAll(${JSON.stringify(selector)}).length`);
  const textOf = (selector) =>
    evaluate(`document.querySelector(${JSON.stringify(selector)})?.textContent ?? ''`);
  const attrOf = (selector, name) =>
    evaluate(`document.querySelector(${JSON.stringify(selector)})?.getAttribute(${JSON.stringify(name)})`);

  const blur = () =>
    evaluate(`(() => {
      const active = document.activeElement;
      if (active && typeof active.blur === 'function') active.blur();
    })()`);

  const press = (key, mods = {}) =>
    evaluate(`(() => {
      const active = document.activeElement;
      const target = active && active !== document.body ? active : document.body;
      const event = new KeyboardEvent('keydown', {
        key: ${JSON.stringify(key)},
        bubbles: true,
        cancelable: true,
        metaKey: ${Boolean(mods.meta)},
        ctrlKey: ${Boolean(mods.ctrl)},
        shiftKey: ${Boolean(mods.shift)},
        altKey: ${Boolean(mods.alt)},
      });
      target.dispatchEvent(event);
      return event.defaultPrevented;
    })()`);

  const typeInto = async (selector, value) => {
    const found = await evaluate(`(() => {
      const el = document.querySelector(${JSON.stringify(selector)});
      if (!el) return false;
      el.focus();
      const proto = el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
      if (setter) setter.call(el, ${JSON.stringify(value)});
      else el.value = ${JSON.stringify(value)};
      el.dispatchEvent(new Event('input', { bubbles: true }));
      return true;
    })()`);
    if (!found) throw new Error(`找不到输入框 ${selector}`);
  };

  const click = async (selector, { index = 0 } = {}) => {
    const point = await evaluate(`(() => {
      const elements = document.querySelectorAll(${JSON.stringify(selector)});
      const el = elements[${index}];
      if (!el) return { error: '元素不存在' };
      el.scrollIntoView({ block: 'center', inline: 'center' });
      const rect = el.getBoundingClientRect();
      if (rect.width <= 0 || rect.height <= 0) return { error: '元素尺寸为 0' };
      const x = rect.left + rect.width / 2;
      const y = rect.top + rect.height / 2;
      const hit = document.elementFromPoint(x, y);
      const hitOk = Boolean(hit && (hit === el || el.contains(hit) || hit.contains(el)));
      const hitName = hit ? hit.tagName + (typeof hit.className === 'string' && hit.className ? '.' + hit.className.split(/\\s+/)[0] : '') : 'null';
      return { x, y, hitOk, hitName };
    })()`);
    if (!point || point.error) throw new Error(`无法点击 ${selector}：${point?.error ?? '未知原因'}`);
    if (!point.hitOk) throw new Error(`点击 ${selector} 时被 ${point.hitName} 遮挡`);
    await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: point.x, y: point.y });
    await cdp.send('Input.dispatchMouseEvent', {
      type: 'mousePressed',
      x: point.x,
      y: point.y,
      button: 'left',
      clickCount: 1,
    });
    await cdp.send('Input.dispatchMouseEvent', {
      type: 'mouseReleased',
      x: point.x,
      y: point.y,
      button: 'left',
      clickCount: 1,
    });
    await sleep(25);
  };

  const layoutSnapshot = () =>
    evaluate(`(() => {
      const rectOf = (selector) => {
        const el = document.querySelector(selector);
        if (!el) return null;
        const rect = el.getBoundingClientRect();
        return [Math.round(rect.left), Math.round(rect.top), Math.round(rect.right), Math.round(rect.bottom)];
      };
      return {
        innerW: innerWidth,
        innerH: innerHeight,
        docW: document.documentElement.scrollWidth,
        docH: document.documentElement.scrollHeight,
        app: rectOf('.app'),
        sidebar: rectOf('.sidebar'),
        logPane: rectOf('#logPane'),
        details: rectOf('#details'),
        terminal: rectOf('#terminal'),
        changes: rectOf('#changesView'),
      };
    })()`);

  const setViewport = async (width, height) => {
    await cdp.send('Emulation.setDeviceMetricsOverride', {
      width,
      height,
      deviceScaleFactor: 1,
      mobile: false,
    });
  };

  const capture = async (name) => {
    if (!options.shotsDir) return;
    mkdirSync(options.shotsDir, { recursive: true });
    const shot = await cdp.send('Page.captureScreenshot', { format: 'png', fromSurface: true });
    writeFileSync(resolve(options.shotsDir, `${name}.png`), Buffer.from(shot.data, 'base64'));
  };

  return {
    evaluate,
    waitFor,
    countOf,
    textOf,
    attrOf,
    blur,
    press,
    typeInto,
    click,
    layoutSnapshot,
    setViewport,
    capture,
  };
}

function createSmoke() {
  return {
    checks: 0,
    steps: [],
    async step(name, run) {
      const started = Date.now();
      try {
        await run();
      } catch (error) {
        error.step = name;
        throw error;
      }
      this.steps.push({ name, ms: Date.now() - started });
      console.log(`  ✓ ${name}（${Date.now() - started} ms）`);
    },
    ok(value, message) {
      this.checks += 1;
      if (!value) throw new Error(message || '断言失败');
    },
    eq(actual, expected, message) {
      this.checks += 1;
      if (actual !== expected) {
        throw new Error(`${message}（期望 ${JSON.stringify(expected)}，实际 ${JSON.stringify(actual)}）`);
      }
    },
    includes(haystack, needle, message) {
      this.checks += 1;
      if (!String(haystack).includes(needle)) {
        throw new Error(`${message}（期望包含 ${JSON.stringify(needle)}，实际 ${JSON.stringify(norm(haystack).slice(0, 160))}）`);
      }
    },
  };
}

async function runSmoke(d, smoke, cdp, options) {
  const { evaluate, waitFor, countOf, textOf, attrOf, blur, press, typeInto, click, layoutSnapshot, setViewport, capture } =
    d;
  const KNIT_PATH = '/Users/zhimoe/code/knit';
  const NSGO_PATH = '/Users/zhimoe/code/nsgo';

  await smoke.step('启动：Log 首屏与界面布局', async () => {
    await waitFor(
      `document.querySelectorAll('#repoList .repo-row[data-repo]').length === 16 &&
       document.querySelectorAll('#commitList .commit-row').length === 11 &&
       document.querySelectorAll('#details .diff-row').length > 0 &&
       document.querySelector('#topRepoName')?.textContent === 'knit'`,
      '首屏加载',
    );
    smoke.eq(await evaluate('document.title'), 'Knit · UI Harness', '页面标题');
    smoke.eq(await countOf('.view-tab'), 4, '视图标签数量');
    smoke.eq(await attrOf('#viewTabLog', 'aria-selected'), 'true', '默认激活 Log 标签');
    smoke.eq(norm(await textOf('#topRepoName')), 'knit', '顶栏当前仓库');
    smoke.eq(await countOf('#repoList .repo-row.active'), 1, '侧栏选中仓库数');
    smoke.includes(norm(await textOf('#repoList .repo-row.active .repo-name')), 'knit', '侧栏选中仓库名');
    smoke.eq(await countOf('#details .file-row'), 3, '提交变更文件数');
    smoke.includes(norm(await textOf('#details .commit-title')), '仓库扫描改为并行分片', '当前提交标题');
    smoke.includes(norm(await textOf('#details .diff-file')), 'scan.ts', '默认展示的 diff 文件');
    smoke.eq((await countOf('#details .diff-row')) > 0, true, 'diff 行渲染');
    smoke.eq(norm(await textOf('#viewChangesCount')), '6', 'Changes 徽标计数');
    smoke.includes(norm(await textOf('#sidebarFoot')), '16 仓库', '侧栏底部仓库计数');
    smoke.eq(await countOf('#logFilters .filter-chip'), 4, 'Log 筛选 chip 数量');
    smoke.eq(await countOf('.toast.error'), 0, '首屏不应出现错误提示');

    const layout = await layoutSnapshot();
    smoke.ok(layout.docW <= layout.innerW + 1, `首屏出现横向滚动条（scrollWidth=${layout.docW}, innerWidth=${layout.innerW}）`);
    smoke.ok(layout.logPane && layout.details, 'Log 分栏缺失');
    smoke.ok(layout.logPane[2] <= layout.details[0] + 1, `Log 面板与详情面板重叠（${layout.logPane} / ${layout.details}）`);
    smoke.ok(layout.details[2] <= layout.innerW + 1, `详情面板超出视口（right=${layout.details[2]}）`);
    smoke.ok(layout.terminal && layout.terminal[3] <= layout.innerH + 1 && layout.terminal[1] < layout.innerH, '底部终端栏被裁切');
    await capture('01-log');
  });

  await smoke.step('侧栏：搜索、筛选与切换仓库', async () => {
    await typeInto('#repoSearch', 'knit');
    await waitFor(`document.querySelectorAll('#repoList .repo-row[data-repo]').length === 1`, '仓库搜索过滤');
    smoke.includes(norm(await textOf('#repoList .repo-row[data-repo] .repo-name')), 'knit', '搜索命中仓库');
    smoke.eq(await countOf('#repoSearchClear:not([hidden])'), 1, '搜索清除按钮应可见');
    await click('#repoSearchClear');
    await waitFor(`document.querySelectorAll('#repoList .repo-row[data-repo]').length === 16`, '清除仓库搜索');

    await click('[data-repofilter="dirty"]');
    await waitFor(`document.querySelectorAll('#repoList .repo-row[data-repo]').length === 11`, '有改动筛选');
    smoke.includes(norm(await textOf('#repoListMeta')), '显示 11', '筛选计数');
    await click('[data-repofilter="all"]');
    await waitFor(`document.querySelectorAll('#repoList .repo-row[data-repo]').length === 16`, '恢复全部仓库');

    await click(`.repo-row[data-repo="${NSGO_PATH}"]`);
    await waitFor(
      `document.querySelector('#topRepoName')?.textContent === 'nsgo' &&
       document.querySelectorAll('#commitList .commit-row').length === 11 &&
       document.querySelector('.repo-row.active[data-repo="${NSGO_PATH}"]')`,
      '切换到 nsgo 仓库',
    );
    smoke.includes(norm(await textOf('#tabProjectBranch')), 'dev', '分支标签随仓库更新');

    await click(`.repo-row[data-repo="${KNIT_PATH}"]`);
    await waitFor(
      `document.querySelector('#topRepoName')?.textContent === 'knit' &&
       document.querySelectorAll('#commitList .commit-row').length === 11 &&
       document.querySelector('.repo-row.active[data-repo="${KNIT_PATH}"]')`,
      '切回 knit 仓库',
    );
    smoke.includes(norm(await textOf('#tabProjectBranch')), 'main', '切回 main 分支');
  });

  await smoke.step('Log：提交搜索、作者筛选、键盘导航与全页 Diff', async () => {
    await blur();
    await press('f', { meta: true });
    await waitFor(`document.activeElement?.id === 'commitSearch'`, '⌘F 聚焦提交搜索');

    await typeInto('#commitSearch', 'Merge');
    await waitFor(`document.querySelectorAll('#commitList .commit-row').length === 1`, '提交信息搜索（防抖）');
    smoke.includes(norm(await textOf('#commitList .commit-row')), 'Merge branch', '搜索命中 Merge 提交');
    await waitFor(`document.querySelector('.commit-title')?.textContent?.includes('Merge branch')`, '搜索结果详情刷新');
    smoke.eq(await countOf('#logFilters .filter-reset'), 1, '搜索后显示清除筛选');
    await click('#commitSearchClear');
    await waitFor(
      `document.querySelectorAll('#commitList .commit-row').length === 11 && document.querySelector('#commitSearch').value === ''`,
      '清除提交搜索',
    );

    await click('#logFilters [data-pop="author"]');
    await waitFor(`document.querySelector('.popover [data-author="bob"]')`, '作者筛选弹层');
    await click('.popover [data-author="bob"]');
    await waitFor(`document.querySelectorAll('#commitList .commit-row').length === 3`, '作者筛选结果');
    smoke.includes(norm(await textOf('#logFilters .filter-chip.active')), 'bob', '作者筛选 chip 激活');
    await click('#logFilters .filter-reset');
    await waitFor(`document.querySelectorAll('#commitList .commit-row').length === 11`, '清除作者筛选');

    await blur();
    await press('ArrowDown');
    await waitFor(`document.querySelector('.commit-row.selected')?.getAttribute('data-commit') === '1'`, '↓ 选择下一提交');
    await waitFor(`document.querySelector('.commit-title')?.textContent?.includes('折叠未变区块')`, '↓ 后详情刷新');
    await press('ArrowUp');
    await waitFor(`document.querySelector('.commit-row.selected')?.getAttribute('data-commit') === '0'`, '↑ 回到首条提交');

    await click('#details .file-row[data-file-index="1"]');
    await waitFor(`document.querySelector('#details .diff-file')?.textContent?.includes('index.nim')`, '切换提交内文件 diff');
    await click('#details [data-diffmode="unified"]');
    await waitFor(`document.querySelector('#details .diff-mode-btn.active[data-diffmode="unified"]')`, '切换统一 diff 模式');
    await click('#details [data-diffmode="split"]');
    await waitFor(`document.querySelector('#details .diff-mode-btn.active[data-diffmode="split"]')`, '切回并排 diff 模式');
    smoke.eq(await countOf('#details .diff-toolbar .diff-expand'), 1, 'Diff 工具栏全屏按钮');

    await click('#details .diff-toolbar .diff-expand');
    await waitFor(`!document.querySelector('#fullDiffPage').hidden && document.querySelector('#fullDiffPage .diff-row')`, '打开全页 Diff');
    smoke.includes(norm(await textOf('#fullDiffPage .fd-path')), 'index.nim', '全页 Diff 当前文件');
    smoke.includes(norm(await textOf('#fullDiffPage .fd-index')), '2 / 3', '全页 Diff 文件序号');
    await blur();
    await press('ArrowRight');
    await waitFor(`document.querySelector('#fullDiffPage .fd-path')?.textContent?.includes('diff.ts')`, '→ 切换全页 Diff 文件');
    smoke.includes(norm(await textOf('#fullDiffPage .fd-index')), '3 / 3', '全页 Diff 序号更新');
    await press('Escape');
    await waitFor(`document.querySelector('#fullDiffPage').hidden === true`, 'Esc 退出全页 Diff');
    await capture('02-log');
  });

  await smoke.step('Changes：分区、文件 diff、暂存 IPC、提交框与放弃确认', async () => {
    await blur();
    await press('2', { meta: true });
    await waitFor(
      `document.querySelector('#viewTabChanges').classList.contains('active') &&
       document.querySelector('#changesView').hidden === false &&
       document.querySelectorAll('#changesTreePanel .tree-file').length === 6 &&
       document.querySelectorAll('#changesDiffPanel .diff-row').length > 0`,
      '⌘2 进入 Changes',
    );
    smoke.eq(await countOf('#changesTreePanel .cv-group[data-group="staged"] .tree-file'), 2, '已暂存文件数');
    smoke.eq(await countOf('#changesTreePanel .cv-group[data-group="unstaged"] .tree-file'), 4, '未暂存文件数');
    smoke.eq(await countOf('#changesTreePanel input[data-check]:checked'), 2, '已勾选暂存文件数');
    smoke.eq(await countOf('#changesTreePanel .tree-section-title'), 1, '未跟踪文件分区');
    smoke.includes(norm(await textOf('#changesTreePanel .cv-tree-summary')), '已暂存 2 · 未暂存 4', 'Changes 分组摘要');
    smoke.includes(norm(await textOf('#composer #commitTarget')), '提交到', '提交框目标分支');
    smoke.eq(await evaluate(`document.querySelector('#commitBtn').disabled`), true, '初始提交按钮应禁用');

    await click('[data-cfile="unstaged:src/config.ts"]');
    await waitFor(`document.querySelector('#changesDiffPanel .diff-file')?.textContent?.includes('config.ts')`, '切换工作区文件 diff');
    smoke.eq(await countOf('#changesTreePanel .tree-file.active'), 1, '当前选中文件高亮');
    smoke.includes(norm(await textOf('#discardChangesBtn')), '放弃所选更改', '放弃按钮按所选范围显示');

    // 真实点击勾选框（label）应触发 Stage.files，并等待刷新链路完成。
    await click('[data-cfile="unstaged:src/config.ts"] .check-wrap');
    await waitFor(
      `(() => {
        const calls = window.__knitSmoke.calls;
        const index = calls.findIndex((call) =>
          call.method === 'Stage.files' && String(call.arg).includes('src/config.ts') && String(call.arg).includes('"staged":true'));
        return index >= 0 && calls.slice(index + 1).some((call) => call.method === 'Repo.changes');
      })()`,
      '勾选文件触发 Stage.files 并刷新',
    );
    await waitFor(`document.querySelector('#changesDiffPanel .diff-file')?.textContent?.includes('config.ts')`, '暂存后重绘 diff 面板');

    await typeInto('#msgBox', 'smoke test commit');
    await waitFor(`document.querySelector('#commitBtn').disabled === false`, '填写提交信息后提交按钮可用');
    smoke.includes(norm(await textOf('#charCount')), '首行 17 / 72', '首行字符计数');

    // 点击「提交」与「提交并推送」：提交行与按钮共用 data-commit，需确保点击未被 Log 提交行处理器吞掉。
    const beforeCommit = await evaluate(`window.__knitSmoke.calls.length`);
    await click('#commitBtn');
    await waitFor(
      `window.__knitSmoke.calls.slice(${beforeCommit}).some((call) =>
        call.method === 'Commit.create' && String(call.arg).includes('"push":false'))`,
      '点击提交按钮触发 Commit.create',
    );
    await waitFor(`document.querySelector('#msgBox').value === ''`, '提交成功后清空提交信息');

    await typeInto('#msgBox', 'smoke test commit & push');
    await waitFor(`document.querySelector('[data-commit="push"]').disabled === false`, '填写提交信息后提交并推送可用');
    const beforePush = await evaluate(`window.__knitSmoke.calls.length`);
    await click('[data-commit="push"]');
    await waitFor(
      `window.__knitSmoke.calls.slice(${beforePush}).some((call) =>
        call.method === 'Commit.create' && String(call.arg).includes('"push":true'))`,
      '点击提交并推送触发 Commit.create(push)',
    );
    await waitFor(`document.querySelector('#msgBox').value === ''`, '提交并推送成功后清空提交信息');

    await typeInto('#msgBox', 'smoke test commit');
    await waitFor(`document.querySelector('#commitBtn').disabled === false`, '再次填写提交信息后按钮可用');
    await typeInto('#msgBox', '');
    await waitFor(`document.querySelector('#commitBtn').disabled === true`, '清空提交信息后提交按钮禁用');

    await click('#discardChangesBtn');
    await waitFor(`document.querySelector('.modal[aria-label="放弃更改"]')`, '打开放弃确认框');
    smoke.includes(norm(await textOf('.modal[aria-label="放弃更改"] .modal-title')), '放弃 1 个文件的本地更改', '放弃确认标题');
    smoke.eq(await countOf('.modal[aria-label="放弃更改"] .discard-item'), 1, '放弃确认列出目标文件');
    smoke.includes(norm(await textOf('.modal[aria-label="放弃更改"] .discard-item')), 'src/config.ts', '放弃目标路径');
    await click('.modal[aria-label="放弃更改"] [data-modal-close="1"]');
    await waitFor(`document.querySelectorAll('#modalRoot .modal').length === 0`, '取消放弃确认');
    await capture('03-changes');
  });

  await smoke.step('Merge：三栏冲突编辑器与冲突块选择', async () => {
    await click('[data-cfile="unstaged:src/core/merge.ts"] .conflict-btn');
    await waitFor(
      `document.querySelector('.modal[aria-label="三栏冲突合并"]') &&
       document.querySelectorAll('.modal[aria-label="三栏冲突合并"] .mpane').length === 3`,
      '打开三栏合并弹窗',
    );
    smoke.eq(await countOf('.modal .cblock'), 1, '冲突块数量');
    smoke.includes(norm(await textOf('#confCount')), '1 处未解决', '初始未解决计数');
    smoke.eq(await evaluate(`document.querySelector('#mergeApply').disabled`), true, '未解决时应用按钮应禁用');

    await click('.modal [data-accept="theirs"][data-block="0"]');
    await waitFor(`document.querySelector('#confCount')?.textContent?.includes('全部已解决')`, '采用合入分支后解决');
    smoke.eq(await evaluate(`document.querySelector('#mergeApply').disabled`), false, '解决后应用按钮可用');

    await click('#mergeToggleEdit');
    await waitFor(`document.querySelector('#mergeEditor')`, '切换编辑结果模式');
    const editorText = await evaluate(`document.querySelector('#mergeEditor').value`);
    smoke.includes(editorText, 'retries: 5', '编辑结果为选中的合入分支');
    smoke.ok(!editorText.includes('<<<<<<<'), '编辑结果不应包含冲突标记');
    smoke.includes(norm(await textOf('#confCount')), '可直接应用', '自定义编辑状态提示');
    await click('#mergeToggleEdit');
    await waitFor(`!document.querySelector('#mergeEditor')`, '返回块选择模式');
    await capture('04-merge');

    await blur();
    await press('Escape');
    await waitFor(`document.querySelectorAll('#modalRoot .modal').length === 0`, 'Esc 关闭合并弹窗');
  });

  await smoke.step('Changes：全页 Diff 与返回', async () => {
    await click('#changesViewHead [data-action="expand-diff"]');
    await waitFor(`!document.querySelector('#fullDiffPage').hidden`, '打开 Changes 全页 Diff');
    smoke.includes(norm(await textOf('#fullDiffPage .fd-source')), 'working tree', '全页 Diff 来源');
    smoke.includes(norm(await textOf('#fullDiffPage .fd-path')), 'config.ts', '全页 Diff 当前文件');
    smoke.includes(norm(await textOf('#fullDiffPage .fd-index')), '/ 6', '全页 Diff 文件总数');
    await blur();
    await press('Escape');
    await waitFor(`document.querySelector('#fullDiffPage').hidden === true`, 'Esc 退出 Changes 全页 Diff');
  });

  await smoke.step('Console / Shelf：数据加载与摘要弹层', async () => {
    await blur();
    await press('3', { meta: true });
    await waitFor(
      `document.querySelector('#viewTabConsole').classList.contains('active') &&
       document.querySelector('#auxView').hidden === false &&
       document.querySelectorAll('#consoleList .cmdrow').length === 6`,
      '⌘3 进入 Console',
    );
    smoke.includes(norm(await textOf('#auxView .aux-title')), 'Git Console', 'Console 标题');
    smoke.includes(norm(await textOf('#consoleList')), 'git status --porcelain=v2 -z', 'Console 命令内容');

    await blur();
    await press('4', { meta: true });
    await waitFor(
      `document.querySelector('#viewTabShelf').classList.contains('active') &&
       document.querySelectorAll('#shelfList .shelf-row').length === 3`,
      '⌘4 进入 Shelf',
    );
    smoke.includes(norm(await textOf('#shelfList')), 'hotfix 临时改动', 'Shelf Stash 项');
    smoke.eq(await countOf('#shelfList .shelf-kind'), 3, 'Shelf 条目类型徽标');
    await click('#shelfList [data-shelfstat]');
    await waitFor(`document.querySelector('.popover .statpre')`, '补丁摘要弹层');
    smoke.includes(norm(await textOf('.popover .statpre')), '1 file changed', '补丁摘要内容');
    await blur();
    await press('Escape');
    await waitFor(`document.querySelectorAll('#popoverRoot .popover').length === 0`, 'Esc 关闭补丁摘要');

    await blur();
    await press('1', { meta: true });
    await waitFor(
      `document.querySelector('#viewTabLog').classList.contains('active') &&
       document.querySelector('#changesView').hidden === true`,
      '⌘1 返回 Log',
    );
  });

  await smoke.step('命令面板与设置弹窗', async () => {
    await click('#cmdSearch');
    await waitFor(`document.querySelector('.popover #cmdPaletteInput')`, '打开命令面板');
    smoke.eq(await countOf('.popover .cmd-group'), 4, '命令面板分组数');
    smoke.includes(norm(await textOf('.popover #cmdPaletteList')), '常用', '命令面板分组标题');
    smoke.ok((await countOf('.popover [data-cmd]')) >= 10, '命令面板选项数量不足');

    await typeInto('#cmdPaletteInput', '设置');
    await waitFor(
      `[...document.querySelectorAll('.popover [data-cmd]')].filter((el) => !el.hidden).length === 1 &&
       !document.querySelector('.popover [data-cmd="settings"]').hidden`,
      '命令面板过滤',
    );
    await click('.popover [data-cmd="settings"]');
    await waitFor(`document.querySelector('.modal[aria-label="应用设置"] #setRoot')`, '从命令面板打开设置');
    smoke.eq(await evaluate(`document.querySelector('#setRoot').value`), '/Users/zhimoe/code', '设置根目录回显');
    smoke.includes(norm(await textOf('.modal[aria-label="应用设置"]')), '工作区与扫描', '设置分区标题');
    smoke.eq(await evaluate(`document.querySelector('#setConfirmDangerous').checked`), true, '危险操作确认默认开启');

    const beforeGlob = await attrOf('[data-settings-glob="node_modules"]', 'aria-pressed');
    await click('[data-settings-glob="node_modules"]');
    const expectedGlob = beforeGlob === 'true' ? 'false' : 'true';
    await waitFor(
      `document.querySelector('[data-settings-glob="node_modules"]').getAttribute('aria-pressed') === '${expectedGlob}'`,
      '设置排除 glob chip 切换',
    );
    await capture('05-settings');
    await click('.modal[aria-label="应用设置"] [data-modal-close="1"]');
    await waitFor(`document.querySelectorAll('#modalRoot .modal').length === 0`, '取消设置弹窗');
  });

  await smoke.step('分支、Reflog、Worktree 与 Rebase 弹窗', async () => {
    await click('#branchMgrBtn');
    await waitFor(
      `document.querySelector('.modal[aria-label="分支、标签与远端管理"]') &&
       document.querySelector('.modal[aria-label="分支、标签与远端管理"] .bm-row')`,
      '打开分支管理',
    );
    smoke.ok((await countOf('.modal .bm-row')) >= 3, '分支列表为空');
    await click('.modal [data-bm-tab="tags"]');
    await waitFor(`document.querySelector('.modal [data-bm-tab="tags"].active') && document.querySelector('.modal [data-tag-push]')`, '切换标签页');
    smoke.includes(norm(await textOf('.modal .bm-row')), 'v0.1.3', '标签列表内容');
    await click('.modal [data-bm-tab="remotes"]');
    await waitFor(`document.querySelector('.modal [data-bm-tab="remotes"].active') && document.querySelector('.modal [data-rm-edit]')`, '切换远端页');
    smoke.includes(norm(await textOf('.modal .bm-row')), 'origin', '远端列表内容');
    await click('.modal [data-bm-tab="branches"]');
    await waitFor(`document.querySelector('.modal [data-bm-tab="branches"].active')`, '返回分支页');
    await click('#bmToggleCreate');
    await waitFor(`document.querySelector('#bmNewName')`, '展开新建分支表单');
    await capture('06-branch');
    await blur();
    await press('Escape');
    await waitFor(`document.querySelectorAll('#modalRoot .modal').length === 0`, 'Esc 关闭分支管理');

    await click('#logPane [data-pop="tools"]');
    await waitFor(`document.querySelector('.popover [data-cmd="reflog"]')`, '打开工具菜单');
    await click('.popover [data-cmd="reflog"]');
    await waitFor(`document.querySelector('.modal[aria-label="Reflog 历史与安全撤销"] .rf-row')`, '打开 Reflog');
    smoke.eq(await countOf('.modal .rf-row'), 2, 'Reflog 记录数');
    smoke.includes(norm(await textOf('.rf-footer .rf-target')), 'HEAD@{0}', 'Reflog 默认回退目标');
    await click('.modal [data-rf-select="1"]');
    await waitFor(`document.querySelector('.modal .rf-footer .rf-target')?.textContent?.includes('HEAD@{1}')`, '选择 Reflog 记录');
    smoke.eq(await countOf('.modal [data-rf-reset]'), 3, 'Reflog 回退模式按钮');
    await blur();
    await press('Escape');
    await waitFor(`document.querySelectorAll('#modalRoot .modal').length === 0`, 'Esc 关闭 Reflog');

    await click('#logPane [data-pop="tools"]');
    await waitFor(`document.querySelector('.popover [data-cmd="worktree"]')`, '再次打开工具菜单');
    await click('.popover [data-cmd="worktree"]');
    await waitFor(`document.querySelector('.modal[aria-label="Worktree / Hand 工作树管理"] .bm-row')`, '打开 Worktree');
    smoke.includes(norm(await textOf('.modal .bm-row')), '主工作区', 'Worktree 主工作区标记');
    await blur();
    await press('Escape');
    await waitFor(`document.querySelectorAll('#modalRoot .modal').length === 0`, 'Esc 关闭 Worktree');

    await click('#cmdSearch');
    await waitFor(`document.querySelector('.popover [data-cmd="rebase"]')`, '打开命令面板');
    await click('.popover [data-cmd="rebase"]');
    await waitFor(`document.querySelector('.modal[aria-label="交互式变基"] .rb-row')`, '打开交互式变基');
    smoke.eq(await countOf('.modal .rb-row'), 3, '变基提交数');
    await click('.modal [data-rb-move="1:-1"]');
    await waitFor(`document.querySelector('.modal [data-rb-idx="0"] .rb-hash')?.textContent?.trim() === '7d21ab0'`, '调整变基顺序');
    smoke.includes(norm(await textOf('.modal .rb-hint')), '最旧在顶部', '变基提示文案');
    await capture('06b-rebase');
    await blur();
    await press('Escape');
    await waitFor(`document.querySelectorAll('#modalRoot .modal').length === 0`, 'Esc 关闭变基');
  });

  await smoke.step('内置终端与主题切换', async () => {
    await click('#terminal [data-action="toggle-terminal"]');
    await waitFor(`document.querySelector('#terminal.open') && document.querySelector('#terminal .term-xterm .xterm')`, '展开内置终端');
    await waitFor(`window.__knitSmoke.calls.some((call) => call.method === 'Term.start')`, '终端发起 PTY 会话');
    await waitFor(
      `document.querySelector('#terminal .xterm-rows')?.textContent?.includes('git status -sb')`,
      '终端渲染 PTY 输出',
    );
    smoke.includes(norm(await textOf('#terminal .term-ctx')), 'knit · main', '终端上下文仓库/分支');
    smoke.eq(await countOf('#terminal .term-tab.active'), 1, '终端活动标签');
    smoke.eq(
      await evaluate(
        `['normal', '0px'].includes(getComputedStyle(document.querySelector('#terminal .xterm-rows')).letterSpacing)`,
      ),
      true,
      '终端字符间距正常（xterm 行容器 letter-spacing 为 0）',
    );
    const termRect = await evaluate(`(() => {
      const el = document.querySelector('#terminal .term-xterm');
      if (!el) return null;
      const rect = el.getBoundingClientRect();
      return [Math.round(rect.width), Math.round(rect.height)];
    })()`);
    smoke.ok(termRect && termRect[0] > 100 && termRect[1] > 60, `终端面板尺寸异常（${JSON.stringify(termRect)}）`);
    await capture('07-terminal');

    await blur();
    await press('j', { ctrl: true });
    await waitFor(`document.querySelector('#terminal').classList.contains('collapsed')`, '⌃J 收起终端');

    const themeBefore = (await evaluate(`document.documentElement.dataset.theme || 'light'`)) === 'dark' ? 'dark' : 'light';
    const themeAfter = themeBefore === 'dark' ? 'light' : 'dark';
    await click('#themeToggleBtn');
    await waitFor(`document.documentElement.dataset.theme === '${themeAfter}'`, '切换主题');
    smoke.ok(await evaluate(`window.localStorage.getItem('knit.theme') === '${themeAfter}'`), '主题应写入 localStorage');
    await waitFor(`window.__knitSmoke.calls.some((call) => call.method === 'Shell.setTheme')`, '主题同步给宿主');
    await click('#themeToggleBtn');
    await waitFor(`(document.documentElement.dataset.theme || 'light') === '${themeBefore}'`, '切回原主题');
  });

  await smoke.step('窄屏布局（1050×680）', async () => {
    await setViewport(1050, 680);
    await waitFor(`innerWidth === 1050 && innerHeight === 680`, '切换到 1050×680 视口');
    await evaluate(`new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done)))`);
    const layout = await layoutSnapshot();
    smoke.ok(layout.docW <= layout.innerW + 1, `窄屏横向溢出（scrollWidth=${layout.docW}, innerWidth=${layout.innerW}）`);
    smoke.ok(layout.app && layout.app[3] <= layout.innerH + 1, `应用底部被裁切（bottom=${layout.app?.[3]}）`);
    smoke.ok(layout.details && layout.details[2] <= layout.innerW + 1, `窄屏详情面板溢出（right=${layout.details?.[2]}）`);
    smoke.ok(layout.logPane && layout.details && layout.logPane[2] <= layout.details[0] + 1, `窄屏 Log 与详情重叠（${layout.logPane} / ${layout.details}）`);
    smoke.ok(layout.terminal && layout.terminal[3] <= layout.innerH + 1, '窄屏底部终端栏被裁切');
    smoke.ok(layout.sidebar && layout.sidebar[2] > 150, `窄屏侧栏宽度异常（${layout.sidebar}）`);
    await capture('08-narrow');

    await click('#viewTabChanges');
    await waitFor(
      `document.querySelector('#changesView').hidden === false &&
       document.querySelectorAll('#changesTreePanel .tree-file').length === 6`,
      '窄屏切换 Changes',
    );
    const changesLayout = await layoutSnapshot();
    smoke.ok(changesLayout.docW <= changesLayout.innerW + 1, `窄屏 Changes 横向溢出（scrollWidth=${changesLayout.docW}）`);
    smoke.ok(changesLayout.changes && changesLayout.changes[2] <= changesLayout.innerW + 1, `窄屏 Changes 超出视口（${changesLayout.changes}）`);
    smoke.ok(changesLayout.terminal && changesLayout.terminal[3] <= changesLayout.innerH + 1, '窄屏 Changes 底部终端栏被裁切');
    await capture('09-narrow-changes');

    await click('#viewTabLog');
    await waitFor(`document.querySelector('#viewTabLog').classList.contains('active')`, '窄屏切回 Log');
    await setViewport(options.width, options.height);
    await waitFor(`innerWidth === ${options.width} && innerHeight === ${options.height}`, '恢复视口');
  });

  await smoke.step('全程无脚本错误、未处理异常或错误提示', async () => {
    const state = await evaluate(`window.__knitSmoke || { jsErrors: [], pageErrors: [], calls: [] }`);
    smoke.eq(state.jsErrors.length, 0, `前端上报错误：${state.jsErrors.join(' | ')}`);
    smoke.eq(state.pageErrors.length, 0, `页面异常：${state.pageErrors.join(' | ')}`);
    smoke.eq(cdp.errors.length, 0, `DevTools 捕获错误：${cdp.errors.join(' | ')}`);
    smoke.eq(await countOf('.toast.error'), 0, '存在错误 Toast');
    smoke.ok(state.calls.length >= 20, `页面与宿主交互次数过少（${state.calls.length}）`);
  });
}

async function main() {
  const chromePath = findChrome();
  if (!chromePath) {
    console.error('找不到 Chrome / Edge / Chromium，请设置 CHROME_PATH 后重试');
    process.exit(1);
  }
  if (!existsSync(targetPath)) {
    console.error(`找不到测试页面：${targetPath}`);
    process.exit(1);
  }
  buildFrontend();

  let browser = null;
  let cdp = null;
  const smoke = createSmoke();
  try {
    browser = await launchChrome(chromePath, viewportWidth, viewportHeight);
    const ws = new WebSocket(browser.page.webSocketDebuggerUrl);
    await new Promise((resolvePromise, rejectPromise) => {
      ws.addEventListener('open', resolvePromise, { once: true });
      ws.addEventListener('error', () => rejectPromise(new Error('CDP WebSocket 连接失败')), { once: true });
    });
    cdp = new Cdp(ws);
    const driver = createDriver(cdp, {
      shotsDir: shotsDir ? resolve(process.cwd(), shotsDir) : '',
      width: viewportWidth,
      height: viewportHeight,
    });

    await cdp.send('Page.enable');
    await cdp.send('Runtime.enable');
    await cdp.send('Log.enable');
    await driver.setViewport(viewportWidth, viewportHeight);
    await cdp.send('Page.addScriptToEvaluateOnNewDocument', { source: INSTRUMENT });

    const loaded = new Promise((resolvePromise) => cdp.on('Page.loadEventFired', resolvePromise));
    const url = pathToFileURL(targetPath).href;
    console.log(`UI 冒烟：${basename(targetPath)} @ ${viewportWidth}×${viewportHeight}（${basename(chromePath)}）`);
    await cdp.send('Page.navigate', { url });
    await Promise.race([loaded, sleep(5000)]);

    await runSmoke(driver, smoke, cdp, { width: viewportWidth, height: viewportHeight });
    console.log(`\nUI 冒烟通过：${smoke.steps.length} 个步骤，${smoke.checks} 项断言`);
  } catch (error) {
    const step = error.step ? `[${error.step}] ` : '';
    console.error(`\n✗ UI 冒烟失败：${step}${error.message || error}`);
    if (cdp && browser) {
      try {
        const shot = await cdp.send('Page.captureScreenshot', { format: 'png', fromSurface: true });
        const failurePath = shotsDir
          ? join(resolve(process.cwd(), shotsDir), 'failure.png')
          : join(tmpdir(), `knit-ui-smoke-failure-${Date.now()}.png`);
        mkdirSync(dirname(failurePath), { recursive: true });
        writeFileSync(failurePath, Buffer.from(shot.data, 'base64'));
        console.error(`失败截图：${failurePath}`);
      } catch {
        /* 截图只是诊断辅助 */
      }
    }
    process.exitCode = 1;
  } finally {
    try {
      cdp?.ws?.close();
    } catch {
      /* 忽略关闭错误 */
    }
    await browser?.close();
  }
}

await main();
