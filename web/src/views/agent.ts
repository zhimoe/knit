import type { AgentConfig, AgentSummary, Commit, Mode, Repo } from '../types';
import { icon, shortPath } from './icons';
import { esc, TERM_MOD } from './util';

export interface AgentLine {
  cls: '' | 'p' | 'ok' | 'dim' | 'warn' | 'ai' | 'err';
  text: string;
  applyCommit?: string;
}

export interface TerminalDrawerState {
  open: boolean;
  repo: Repo | null;
  commit: Commit | null;
  changesCount: number;
  termTab: string;
  mode: Mode;
  skills: Record<string, boolean>;
  config: AgentConfig | null;
  running: boolean;
  busy: boolean;
  queuedPos: number;
  dirtyWarning: boolean;
  lines: AgentLine[];
}

const MODE_LABELS: Record<Mode, string> = {
  read: '读代码',
  commit: '提交',
  review: '审查',
};

const FALLBACK_AGENTS: AgentSummary[] = [
  { id: 'codex', label: 'Codex', command: 'codex' },
  { id: 'claude', label: 'Claude', command: 'claude' },
  { id: 'gemini', label: 'Gemini', command: 'gemini' },
  { id: 'pi', label: 'Pi', command: 'pi' },
];

function renderTermTab(activeTab: string): string {
  const active = activeTab === 'term';
  return `<button class="term-tab ${active ? 'active' : ''}" type="button" data-termtab="term" title="内置终端">
    ${icon('terminal')}<span>终端</span>
  </button>`;
}

function renderAgentTab(agent: AgentSummary, activeTab: string): string {
  const active = agent.id === activeTab;
  const unavailable = agent.available === false;
  const label = agent.label || agent.id;
  const glyph = agent.id === 'pi' ? '<span class="pi-glyph">π</span>' : icon('sparkles');
  const title = unavailable
    ? `${label}（未检测到命令 "${agent.command}"，点击查看配置路径）`
    : `${label}（${agent.command}）`;
  return `<button class="term-tab ${active ? 'active' : ''} ${unavailable ? 'unavailable' : ''}" type="button" data-termtab="${esc(
    agent.id,
  )}" title="${esc(title)}">
    ${glyph}<span>${esc(label)}</span>${unavailable ? '<span class="term-tab-dot" aria-hidden="true"></span>' : ''}
  </button>`;
}

function renderMessage(line: AgentLine): string {
  let cls = 't-out';
  let prefix = '';
  if (line.cls === 'p') {
    cls = 't-cmd';
    prefix = '❯';
  } else if (line.cls === 'ai') {
    cls = 't-agent';
    prefix = '▸';
  } else if (line.cls === 'ok' || line.cls === 'dim' || line.cls === 'warn') {
    cls = 't-system';
    prefix = '▍';
  } else if (line.cls === 'err') {
    cls = 't-system';
    prefix = '✕';
  }
  const style = line.cls === 'err' ? ' style="color:var(--red)"' : line.cls === 'warn' ? ' style="color:var(--orange)"' : '';
  const actions = line.applyCommit
    ? `<div class="term-actions-row">
        <button class="term-action" type="button" data-apply-commit="${esc(encodeURIComponent(line.applyCommit))}">
          ${icon('check')}填入提交框
        </button>
      </div>`
    : '';
  return `<div class="t-message"><div class="t-line ${cls}"${style}><span class="t-prefix">${prefix}</span><span>${esc(
    line.text,
  )}</span></div>${actions}</div>`;
}

export function renderTerminalPanel(state: TerminalDrawerState): { className: string; html: string } {
  const { repo, commit, open, termTab, mode, skills, config, running, queuedPos, dirtyWarning, lines } = state;
  const agents = config?.agents.length ? config.agents : FALLBACK_AGENTS;
  if (!repo) {
    return {
      className: 'terminal collapsed',
      html: `<div class="term-head"><div class="term-tabs">${renderTermTab(termTab)}</div><span class="term-collapsed-hint">没有选中的仓库</span></div>`,
    };
  }

  const isAgent = termTab !== 'term';
  const currentAgent = isAgent ? agents.find((a) => a.id === termTab) ?? agents[0] ?? null : null;
  const agentLabel = currentAgent?.label || currentAgent?.id || termTab;
  const agentUnavailable = Boolean(isAgent && currentAgent && currentAgent.available === false);
  const isWorktreeCtx = mode === 'commit';
  const ctxLabel = isWorktreeCtx
    ? `worktree · ${state.changesCount} files`
    : commit
      ? `@ ${commit.shortHash} · ${repo.branch ?? 'detached'}`
      : `${repo.name} · ${repo.branch ?? 'detached'}`;

  const availableSkills = config?.skills.length
    ? config.skills.map((s) => s.id)
    : ['understanding-anything', 'commit-msg', 'repo-map', 'changelog'];
  const activeSkills = availableSkills.filter((id) => skills[id]);

  const headerActions = isAgent
    ? `
      <div class="mode-seg" role="group" aria-label="Agent 模式">
        ${(['read', 'commit', 'review'] as Mode[])
          .map(
            (m) =>
              `<button class="mode-btn ${mode === m ? 'active' : ''}" type="button" data-mode="${m}" title="${MODE_LABELS[m]}模式">${MODE_LABELS[m]}</button>`,
          )
          .join('')}
      </div>
      <span class="term-ctx ${isWorktreeCtx ? 'worktree' : ''}" title="${esc(ctxLabel)}">
        ${icon(isWorktreeCtx ? 'file' : 'crosshair')}<span>${esc(ctxLabel)}</span>
      </span>
      <button class="term-icon-btn" type="button" data-pop="skills" data-popover-trigger="1" title="配置固定 skills">
        ${icon('gear')}
      </button>`
    : `
      <span class="term-ctx" title="${esc(shortPath(repo.path))}">
        ${icon('terminal')}<span>${esc(repo.name)} · ${esc(repo.branch ?? 'detached')}</span>
      </span>`;

  const statusChips =
    (queuedPos ? `<span class="skill-chip" style="color:var(--orange)">排队中 #${queuedPos}</span>` : '') +
    (dirtyWarning
      ? `<span class="skill-chip" style="color:var(--red)">⚠ 工作区已变脏</span>
         <button class="diff-tool-btn" type="button" data-act="agent-restore">恢复到打开前</button>`
      : '');

  const unavailableNotice = agentUnavailable
    ? `<div class="term-unavail-bar">
        <span>未检测到命令 <code>${esc(currentAgent?.command ?? '')}</code>（请安装对应 CLI 或在 <code>agents.json</code> 中配置路径）</span>
        <span class="spacer"></span>
        <button class="diff-tool-btn" type="button" data-act="open-agents-config">${icon('edit')} 打开 agents.json</button>
        <button class="diff-tool-btn" type="button" data-act="reload-agent-config">${icon('refresh')} 重新检测</button>
      </div>`
    : '';

  const banner = isAgent
    ? `
    <div class="agent-banner">
      <span class="ab-agent">${icon('sparkles')}${esc(agentLabel)}</span>
      <span class="ab-mode">${MODE_LABELS[mode]}模式</span>
      <span class="ab-skills-label">skills</span>
      ${
        activeSkills.length
          ? activeSkills.map((id) => `<span class="skill-chip" title="${esc(id)}">${esc(id)}</span>`).join('')
          : `<span class="skill-chip none">未启用 skill</span>`
      }
      ${statusChips}
      <span class="ab-context">${esc(ctxLabel)}</span>
    </div>${unavailableNotice}`
    : '';

  const placeholder =
    termTab === 'term'
      ? running
        ? '输入命令回车执行…'
        : '输入命令回车自动启动终端…'
      : agentUnavailable
        ? `未检测到 ${currentAgent?.command ?? agentLabel}，请点击上方「打开 agents.json」配置路径`
        : mode === 'commit'
          ? '提交模式：点击 Changes 页「✨ 生成」或输入补充要求回车'
          : mode === 'read'
            ? '读代码模式只读；点击模式切换为「审查」可交互对话'
            : '输入问题回车发送给 agent…';

  const inputDisabled = isAgent && (mode === 'read' || agentUnavailable);

  const body = open
    ? `
    <div class="term-body">
      ${banner}
      <div class="term-scroll" id="termBody">
        ${
          lines.length
            ? lines.map(renderMessage).join('')
            : `<div class="t-line t-out"><span class="t-prefix"></span><span>${
                isAgent
                  ? agentUnavailable
                    ? `${esc(agentLabel)} 不可用 · 请先安装 "${esc(currentAgent?.command ?? '')}" 或在 agents.json 配置绝对路径。`
                    : `${esc(agentLabel)} 已就绪 · 点击上方模式胶囊启动会话，或点提交详情里的「AI 分析」。`
                  : '终端已就绪 · 输入命令回车执行。'
              }</span></div>`
        }
        ${
          running
            ? `<div class="t-line t-agent"><span class="t-prefix">▸</span><span class="typing"><i></i><i></i><i></i></span></div>`
            : ''
        }
      </div>
      <div class="term-input-row">
        <span class="term-prompt">${icon('chevron-right')}</span>
        <input class="term-input" id="termInput" type="text" autocomplete="off" spellcheck="false"
          placeholder="${esc(placeholder)}" ${inputDisabled ? 'disabled' : ''}>
        <span class="term-hint">${termTab === 'term' ? '↵ 执行' : '↵ 发送'}</span>
        <button class="term-send" type="button" data-action="term-send" title="发送" ${inputDisabled ? 'disabled' : ''}>${icon('send')}</button>
      </div>
    </div>`
    : `
    <div class="term-body">
      <div class="term-collapsed-hint">${esc(ctxLabel)}</div>
    </div>`;

  const html = `
    <div class="term-head">
      <div class="term-tabs">
        ${renderTermTab(termTab)}
        ${agents.map((a) => renderAgentTab(a, termTab)).join('')}
      </div>
      <div class="term-actions">
        ${headerActions}
        <button class="term-icon-btn" type="button" id="termClear" title="清屏 / 重置当前会话">${icon('refresh')}</button>
        <button class="term-icon-btn" type="button" data-action="toggle-terminal" title="${open ? `收起终端（${TERM_MOD}J）` : `展开终端（${TERM_MOD}J）`}">
          ${icon(open ? 'chevron-down' : 'chevron-up')}
        </button>
      </div>
    </div>
    ${body}`;

  return { className: `terminal ${open ? 'open' : 'collapsed'}`, html };
}

export const agentPromptLine = (repoName: string, mode: Mode, skills: Record<string, boolean>, rev: string): string => {
  const enabled = Object.keys(skills)
    .filter((key) => skills[key])
    .join(',');
  const target = mode === 'commit' ? '--staged' : `--rev=${rev || 'HEAD'}`;
  return `agent --repo=${repoName} --mode=${mode} --skills=${enabled || 'none'} ${target}`;
};
