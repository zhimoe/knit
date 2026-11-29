// Agent / shell drawer sessions and real-time host event bridge.

import { api, installEventBridge, onEvent } from '../api';
import type {
  AgentExitEvent,
  AgentOutputEvent,
  AgentQueuedEvent,
  AgentStartedEvent,
  GitCommandEvent,
  Mode,
  RepoChangedEvent,
} from '../types';
import { saveDraft } from '../draft';
import { agentPromptLine, type AgentLine } from '../views/agent';
import { shortPath } from '../views/icons';
import { dirtyTotal, stripAnsi } from '../views/util';
import { currentCommit, selectedRepo, state, updateRepo, watchRefreshed } from '../state';
import { toast } from '../ui-feedback';
import {
  renderChangesArea,
  renderConsoleOnly,
  renderLogArea,
  renderSidebarOnly,
  renderTerminalOnly,
  renderViewBar,
  report,
} from '../render';
import { loadChanges, refreshStatus, stopAgent } from './loader';

export function pushAgentLine(cls: AgentLine['cls'], text: string, applyCommit?: string): void {
  state.agentLines.push({ cls, text, applyCommit });
  if (state.agentLines.length > 400) state.agentLines.splice(0, state.agentLines.length - 400);
  renderTerminalOnly();
}


export async function startAgentSession(
  opts: { mode?: Mode; oneShot?: 'commit'; rev?: string } = {},
): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  if (opts.mode) state.mode = opts.mode;
  if (state.termTab === 'term') state.termTab = 'pi';
  state.termOpen = true;
  await stopAgent();

  const rev = opts.rev ?? currentCommit()?.hash ?? 'HEAD';
  const enabledSkills = Object.keys(state.skills).filter((key) => state.skills[key]);
  const sessionId = `ag-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`;
  const agentId = state.termTab === 'codex' ? 'codex' : state.config?.defaultAgent ?? 'pi';

  state.agentSession = sessionId;
  state.agentRunning = true;
  state.agentBusy = true;
  state.agentOneShot = opts.oneShot ?? null;
  state.agentOutputRaw = '';
  state.agentDirtyBefore = dirtyTotal(repo);
  state.msgAtAgentStart = state.msg;
  state.agentDirtyRecovery = null;

  pushAgentLine('p', agentPromptLine(repo.name, state.mode, state.skills, rev.slice(0, 7)));
  renderTerminalOnly();

  void api
    .agentStart({
      path: repo.path,
      sessionId,
      mode: state.mode,
      skills: enabledSkills,
      rev,
      agent: agentId,
    })
    .catch((error) => {
      if (state.agentSession === sessionId) {
        state.agentRunning = false;
        state.agentBusy = false;
        state.agentSession = null;
        state.agentOneShot = null;
        pushAgentLine('err', `启动失败：${error instanceof Error ? error.message : String(error)}`);
      }
    });
}

export async function startShellSession(): Promise<void> {
  const repo = selectedRepo();
  if (!repo) return;
  if (state.termSession) return;
  const sessionId = `sh-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`;
  state.termSession = sessionId;
  state.termOpen = true;
  pushAgentLine('dim', `启动终端 · ${shortPath(repo.path)}`);
  renderTerminalOnly(true);

  void api
    .agentStart({
      path: repo.path,
      sessionId,
      mode: 'term',
      skills: [],
    })
    .catch((error) => {
      if (state.termSession === sessionId) {
        state.termSession = null;
        pushAgentLine('err', `终端启动失败：${error instanceof Error ? error.message : String(error)}`);
      }
    });
}

export async function sendTerminalInput(): Promise<void> {
  const input = document.getElementById('termInput') as HTMLInputElement | null;
  if (!input) return;
  const text = input.value;
  if (!text.trim()) return;
  input.value = '';

  if (state.termTab === 'term') {
    pushAgentLine('p', text);
    if (!state.termSession) {
      state.pendingWrites.push(`${text}\n`);
      await startShellSession();
      return;
    }
    await api.agentWrite(state.termSession, `${text}\n`).catch(report);
    return;
  }

  pushAgentLine('p', text);
  if (!state.agentSession) {
    state.pendingWrites.push(`${text}\n`);
    await startAgentSession({ mode: state.mode });
    return;
  }
  await api.agentWrite(state.agentSession, `${text}\n`).catch(report);
}

// --- host events ----------------------------------------------------------

export function installHostEvents(): void {
  installEventBridge();

  onEvent('repo:changed', (raw) => {
    const ev = raw as RepoChangedEvent;
    if (!ev?.path) return;
    const prev = watchRefreshed.get(ev.path) ?? 0;
    if (Date.now() - prev < 500) return;
    watchRefreshed.set(ev.path, Date.now());
    void refreshStatus([ev.path]);
    if (ev.path === state.selectedPath) {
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

  onEvent('agent:queued', (raw) => {
    const ev = raw as AgentQueuedEvent;
    if (ev.sessionId !== state.agentSession) return;
    state.agentQueuedPos = ev.position;
    pushAgentLine('dim', `并发槽位已满，排队中 #${ev.position}…`);
  });

  onEvent('agent:started', (raw) => {
    const ev = raw as AgentStartedEvent;
    if (ev.sessionId === state.agentSession) {
      state.agentQueuedPos = 0;
      pushAgentLine('ok', `✓ 会话已启动 · ${ev.command}`);
    }
    if ((ev.sessionId === state.termSession || ev.sessionId === state.agentSession) && state.pendingWrites.length) {
      const queued = state.pendingWrites.splice(0);
      for (const chunk of queued) {
        void api.agentWrite(ev.sessionId, chunk).catch(() => undefined);
      }
    }
  });

  onEvent('agent:output', (raw) => {
    const ev = raw as AgentOutputEvent;
    if (ev.sessionId !== state.agentSession && ev.sessionId !== state.termSession) return;
    const clean = stripAnsi(ev.chunk ?? '');
    if (!clean) return;
    if (ev.sessionId === state.agentSession) {
      state.agentOutputRaw += clean;
      const lines = clean.replace(/\r/g, '').split('\n').filter((l) => l.length > 0);
      for (const line of lines) {
        pushAgentLine(ev.stream === 'err' ? 'err' : 'ai', line);
      }
    } else {
      pushAgentLine(ev.stream === 'err' ? 'err' : '', clean.replace(/\n$/, ''));
    }
  });

  onEvent('agent:exit', (raw) => {
    const ev = raw as AgentExitEvent;
    if (ev.sessionId === state.termSession) {
      state.termSession = null;
      pushAgentLine('dim', `终端已退出（code ${ev.code}）`);
      return;
    }
    if (ev.sessionId !== state.agentSession) return;
    const oneShot = state.agentOneShot;
    const fullOut = (ev.output || state.agentOutputRaw).trim();
    state.agentSession = null;
    state.agentRunning = false;
    state.agentBusy = false;
    state.agentQueuedPos = 0;
    state.agentOneShot = null;

    if (ev.error) {
      pushAgentLine('err', ev.error);
    } else if (oneShot === 'commit' && fullOut) {
      const repo = selectedRepo();
      if (repo && state.msg === state.msgAtAgentStart) {
        state.msg = fullOut;
        const ts = Date.now();
        state.draft = { text: fullOut, ts };
        saveDraft(repo.id, fullOut);
        toast('已根据暂存 diff 生成提交信息', 'success');
      }
      pushAgentLine('ok', '已生成提交信息，可一键填入提交框：', fullOut);
      if (state.tab === 'changes') renderChangesArea();
    } else {
      pushAgentLine(ev.code === 0 ? 'dim' : 'warn', `会话结束（退出码 ${ev.code}）`);
    }

    // Read-only mode dirty worktree guardrail
    const repo = selectedRepo();
    if (repo && state.mode === 'read' && ev.snapshotSha) {
      void api.status([repo.path]).then((res) => {
        const updated = res.repos[0];
        if (updated) {
          updateRepo(updated);
          if (dirtyTotal(updated) > state.agentDirtyBefore) {
            state.agentDirtyRecovery = {
              path: repo.path,
              snapshotSha: ev.snapshotSha ?? '',
              preUntracked: ev.preUntracked ?? [],
            };
            pushAgentLine('warn', '⚠ 只读会话期间工作区被修改，可点「恢复到打开前」还原');
          }
          renderSidebarOnly();
          renderTerminalOnly();
        }
      });
    } else {
      renderTerminalOnly();
    }
  });
}
