// xterm.js terminal instances for the built-in terminal drawer.
//
// Each terminal tab owns one xterm instance and one DOM pane. Instances are
// kept outside the HTML renderer so normal UI re-renders never destroy them.

import { Terminal } from '@xterm/xterm';
import type { ITheme } from '@xterm/xterm';
import { FitAddon } from '@xterm/addon-fit';
import { api } from './api';
import { state } from './state';

const DARK_TERMINAL_THEME: ITheme = {
  background: '#141720',
  foreground: '#d7dbe4',
  cursor: '#5b8cff',
  cursorAccent: '#141720',
  selectionBackground: 'rgba(91, 140, 255, 0.30)',
  black: '#1b1d24',
  red: '#f07178',
  green: '#86c5a3',
  yellow: '#d3b276',
  blue: '#76a0e8',
  magenta: '#c792ea',
  cyan: '#89ddff',
  white: '#d7dbe4',
  brightBlack: '#5c6370',
  brightRed: '#ff8b92',
  brightGreen: '#9ed8b8',
  brightYellow: '#e6c68f',
  brightBlue: '#8fb4f2',
  brightMagenta: '#d6a8f5',
  brightCyan: '#a4e6ff',
  brightWhite: '#f1f3f8',
};

const LIGHT_TERMINAL_THEME: ITheme = {
  background: '#f8fafc',
  foreground: '#1f2937',
  cursor: '#2563eb',
  cursorAccent: '#f8fafc',
  selectionBackground: 'rgba(37, 99, 235, 0.20)',
  black: '#24292f',
  red: '#cf222e',
  green: '#116329',
  yellow: '#7d4e00',
  blue: '#0969da',
  magenta: '#8250df',
  cyan: '#1b7c83',
  white: '#6e7781',
  brightBlack: '#57606a',
  brightRed: '#a40e26',
  brightGreen: '#1a7f37',
  brightYellow: '#633c01',
  brightBlue: '#218bff',
  brightMagenta: '#a475f9',
  brightCyan: '#3192aa',
  brightWhite: '#8c959f',
};

const currentTerminalTheme = (): ITheme =>
  document.documentElement.dataset.theme === 'dark' ? DARK_TERMINAL_THEME : LIGHT_TERMINAL_THEME;

/** Re-colour every live xterm instance after the app theme flips. */
export function applyTerminalTheme(): void {
  const theme = currentTerminalTheme();
  for (const instance of instances.values()) {
    instance.terminal.options.theme = theme;
  }
}

interface TerminalInstance {
  terminal: Terminal;
  fitAddon: FitAddon;
  pane: HTMLDivElement;
  host: HTMLDivElement;
  resizeObserver: ResizeObserver | null;
  pendingInput: string;
  /** Serialises Term.write calls so pasted chunks cannot overtake keystrokes. */
  writeChain: Promise<void>;
  repoPath: string;
}

const instances = new Map<string, TerminalInstance>();
const fitFrames = new Map<string, number>();
let inputStarter: ((tabId: string) => void) | null = null;

// One JSON payload must stay below 256 KB; 48 KiB of UTF-8 becomes ~64 KiB
// after base64, leaving room for the envelope.
const INPUT_CHUNK_BYTES = 48 * 1024;

const encodeBytesBase64 = (bytes: Uint8Array): string => {
  let binary = '';
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary);
};

const queueInput = (instance: TerminalInstance, sessionId: string, text: string): void => {
  const bytes = new TextEncoder().encode(text);
  if (bytes.length === 0) return;
  instance.writeChain = instance.writeChain
    .then(async () => {
      for (let offset = 0; offset < bytes.length; offset += INPUT_CHUNK_BYTES) {
        const chunk = bytes.subarray(offset, offset + INPUT_CHUNK_BYTES);
        await api.termWrite(sessionId, encodeBytesBase64(chunk));
      }
    })
    .catch(() => undefined);
};

export const decodeBase64 = (encoded: string): Uint8Array => {
  const binary = atob(encoded);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
  return bytes;
};

export function setTerminalInputStarter(fn: (tabId: string) => void): void {
  inputStarter = fn;
}

const tabById = (tabId: string) => state.termTabs.find((tab) => tab.id === tabId) ?? null;

export function mountTerminal(tabId: string, repoPath: string): void {
  if (instances.has(tabId)) return;
  const body = document.getElementById('termBody');
  if (!body) return;

  const pane = document.createElement('div');
  pane.className = 'term-pane';
  pane.dataset.termPane = tabId;
  const host = document.createElement('div');
  host.className = 'term-xterm';
  host.dataset.termHost = tabId;
  pane.appendChild(host);
  body.appendChild(pane);

  const preferredFont = state.host?.terminal?.fontFamily;
  const fallbackFonts = '"SF Mono", Consolas, DuoCode, "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", monospace';
  const terminal = new Terminal({
    cursorBlink: true,
    fontFamily: preferredFont ? `${CSS.escape(preferredFont)}, ${fallbackFonts}` : fallbackFonts,
    fontSize: 12.5,
    lineHeight: 1.15,
    scrollback: 5000,
    convertEol: false,
    theme: currentTerminalTheme(),
  });
  const fitAddon = new FitAddon();
  terminal.loadAddon(fitAddon);
  terminal.open(host);

  const instance: TerminalInstance = {
    terminal,
    fitAddon,
    pane,
    host,
    resizeObserver: null,
    pendingInput: '',
    writeChain: Promise.resolve(),
    repoPath,
  };
  instances.set(tabId, instance);

  terminal.onData((data) => {
    const tab = tabById(tabId);
    if (tab?.sessionId && tab.ready) {
      queueInput(instance, tab.sessionId, data);
    } else {
      instance.pendingInput += data;
      inputStarter?.(tabId);
    }
  });
  terminal.onResize(({ cols, rows }) => {
    const tab = tabById(tabId);
    if (tab?.sessionId) {
      void api.termResize(tab.sessionId, cols, rows).catch(() => undefined);
    }
  });
  instance.resizeObserver = new ResizeObserver(() => scheduleFit(tabId));
  instance.resizeObserver.observe(host);
  scheduleFit(tabId);
  if (state.termOpen) inputStarter?.(tabId);
}

export function disposeTerminal(tabId: string): void {
  const frame = fitFrames.get(tabId);
  if (frame) {
    cancelAnimationFrame(frame);
    fitFrames.delete(tabId);
  }
  const instance = instances.get(tabId);
  if (!instance) return;
  instance.resizeObserver?.disconnect();
  instance.terminal.dispose();
  instance.pane.remove();
  instances.delete(tabId);
}

export function disposeAllTerminals(): void {
  for (const tabId of [...instances.keys()]) disposeTerminal(tabId);
}

export function hasTerminal(tabId: string): boolean {
  return instances.has(tabId);
}

export function terminalRepo(tabId: string): string {
  return instances.get(tabId)?.repoPath ?? '';
}

export function setActiveTerminal(tabId: string): void {
  for (const [id, instance] of instances) {
    instance.pane.hidden = id !== tabId;
  }
  if (tabId) scheduleFit(tabId);
}

function scheduleFit(tabId: string): void {
  if (fitFrames.has(tabId)) return;
  const frame = requestAnimationFrame(() => {
    fitFrames.delete(tabId);
    fitTerminal(tabId);
  });
  fitFrames.set(tabId, frame);
}

export function fitTerminal(tabId: string): void {
  const instance = instances.get(tabId);
  if (!instance) return;
  if (instance.host.clientWidth <= 0 || instance.host.clientHeight <= 0) return;
  try {
    instance.fitAddon.fit();
  } catch {
    /* hidden or detached during a re-render */
  }
}

export function focusTerminal(tabId: string): void {
  instances.get(tabId)?.terminal.focus();
}

export function clearTerminal(tabId: string): void {
  const terminal = instances.get(tabId)?.terminal;
  terminal?.clear();
  terminal?.focus();
}

export function writeTerminal(tabId: string, bytes: Uint8Array): void {
  instances.get(tabId)?.terminal.write(bytes);
}

export function terminalSize(tabId: string): { cols: number; rows: number } {
  const terminal = instances.get(tabId)?.terminal;
  return { cols: terminal?.cols ?? 80, rows: terminal?.rows ?? 24 };
}

export function sendPendingInput(tabId: string, sessionId: string): void {
  const instance = instances.get(tabId);
  if (!instance || !instance.pendingInput || !sessionId) return;
  const text = instance.pendingInput;
  instance.pendingInput = '';
  queueInput(instance, sessionId, text);
}
