import type { ReflogEntry, Repo } from '../types';
import { absTime, icon, timeCompact } from './icons';
import { esc } from './util';

export interface ReflogModalOptions {
  repo: Repo;
  entries: ReflogEntry[];
  loading: boolean;
  busy: boolean;
  selected: number;
}

export function renderReflogModal({ repo, entries, loading, busy, selected }: ReflogModalOptions): string {
  const selectedIndex = Math.max(0, Math.min(selected, Math.max(0, entries.length - 1)));
  const target = entries[selectedIndex] ?? null;
  const body = loading
    ? `<div class="diff-empty" style="padding:36px 0"><span>正在读取 Reflog 历史…</span></div>`
    : !entries.length
      ? `<div class="diff-empty" style="padding:36px 0">${icon('history')}<span>当前仓库没有 Reflog 记录。</span></div>`
      : entries
          .map(
            (e, idx) => `
          <div class="rf-row${idx === 0 ? ' current' : ''}${idx === selectedIndex ? ' selected' : ''}"
            data-rf-select="${idx}" role="button" tabindex="0" title="点击选择这条记录作为回退目标">
            <span class="rf-radio" aria-hidden="true">${idx === selectedIndex ? '●' : ''}</span>
            <span class="rf-sel">${esc(e.selector)}</span>
            <span class="rf-hash" title="${esc(e.hash)}">${esc(e.shortHash)}</span>
            <span class="rf-act" title="${esc(e.action)}">${esc(e.action)}</span>
            <span class="rf-time" title="${esc(absTime(e.epochMs))}">${esc(timeCompact(e.epochMs))}</span>
          </div>`,
          )
          .join('');

  const footer =
    !loading && target
      ? `
        <div class="rf-footer">
          <div class="rf-target">
            ${icon('undo')}
            <span>回退目标：<b>${esc(target.selector)}</b> <code>${esc(target.shortHash)}</code></span>
          </div>
          <div class="rf-actions">
            <button class="btn" type="button" data-rf-reset="${esc(target.hash)}" data-rf-mode="soft" ${
              busy ? 'disabled' : ''
            } title="git reset --soft：只移动 HEAD，改动保留在暂存区">Soft · 保留暂存</button>
            <button class="btn" type="button" data-rf-reset="${esc(target.hash)}" data-rf-mode="mixed" ${
              busy ? 'disabled' : ''
            } title="git reset --mixed：移动 HEAD 并重置暂存区，改动保留在工作区">Mixed · 保留工作区</button>
            <button class="btn danger" type="button" data-rf-reset="${esc(target.hash)}" data-rf-mode="hard" ${
              busy ? 'disabled' : ''
            } title="git reset --hard：强制回退到此状态，丢弃已跟踪改动（操作前先保存快照）">Hard · 丢弃改动</button>
          </div>
        </div>`
      : '';

  return `
    <div class="modal-backdrop" data-modal-backdrop="1">
      <div class="modal wide-md" role="dialog" aria-modal="true" aria-label="Reflog 历史与安全撤销">
        <div class="mhead">
          <span class="mhead-title">${icon('undo')} Reflog 历史 · ${esc(repo.name)}</span>
          <span class="mbadge">${entries.length} 条记录</span>
          <span class="spacer"></span>
          <button class="btn" type="button" id="rfRefreshBtn" ${loading || busy ? 'disabled' : ''}>${icon('refresh')} 刷新</button>
          <button class="btn" type="button" data-modal-close="1">关闭</button>
        </div>

        <div class="modal-body" style="padding:10px 14px">
          <div class="rf-tip">
            ${icon('history')}
            <span>Reflog 记录了本机 HEAD 的每一次移动（commit / checkout / rebase / reset）：先选中一条记录，再选择回退模式。</span>
          </div>
          <div class="rf-tip rf-modes">
            <span><b>Soft</b> 只移动 HEAD，改动保留在暂存区</span>
            <span><b>Mixed</b> 移动 HEAD 并重置暂存区，改动保留在工作区</span>
            <span><b>Hard</b> 丢弃工作区与暂存区改动（已跟踪改动先存快照）</span>
          </div>
          <div class="rf-list">${body}</div>
          ${footer}
        </div>
      </div>
    </div>`;
}
