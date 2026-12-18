import type { ShelfItem } from '../types';
import { icon } from './icons';
import { esc } from './util';

export const renderShelf = (items: ShelfItem[]): string => `
  <div class="aux-head">
    ${icon('layers')}
    <span class="aux-title">Shelf · 补丁 / Stash / 快照</span>
    <span class="aux-sub">补丁与 Stash 可随时应用；快照是放弃更改或重置前自动保存的恢复点</span>
    <span class="spacer"></span>
    <button class="btn primary" type="button" data-act="stash-push" title="使用 git stash push -u 暂存全部改动（含未跟踪文件）并清空工作区">${icon('layers')} Stash 全部改动</button>
    <button class="btn" type="button" data-act="shelfsave" title="把当前工作区改动导出为补丁文件，保存在 .git/knit/shelf/（保留工作区）">${icon('file-plus')} 保存为补丁</button>
    <button class="btn" type="button" data-act="shelfimport" title="导入外部 .patch / .diff 文件到 Shelf">导入补丁…</button>
  </div>
  <div class="aux-scroll" id="shelfList">${
    items.length
      ? items
          .map((item) => {
            const kindLabel = item.kind === 'snapshot' ? '快照' : item.kind === 'stash' ? 'Stash' : '补丁';
            return `<div class="shelf-row">
              <span class="shelf-kind ${item.kind === 'stash' ? 'stash' : item.kind === 'snapshot' ? 'snapshot' : ''}">${kindLabel}</span>
              <div class="shelf-info">
                <div class="shelf-name">${esc(item.name)}</div>
                <div class="shelf-sub">${esc(item.subtitle)}</div>
              </div>
              <button class="btn" type="button" data-shelfstat="${esc(item.id)}" data-popover-trigger="1" title="查看补丁涉及的文件与行数统计（git apply --stat），不展开完整 diff">补丁摘要</button>
              <button class="btn primary" type="button" data-shelfapply="${esc(item.id)}" title="把该补丁 / Stash / 快照的改动应用回工作区（不会自动暂存）">应用</button>
              ${
                item.kind === 'stash'
                  ? `<button class="btn shelf-pop-btn" type="button" data-shelfpop="${esc(item.id)}" title="应用并同时从 git stash 列表移除（git stash pop）">应用并移除</button>`
                  : ''
              }
              <button class="btn danger" type="button" data-shelfdrop="${esc(item.id)}" title="从 Shelf 删除该项（不影响工作区）">${icon('trash')}</button>
            </div>`;
          })
          .join('')
      : `<div class="cv-clean-state">${icon('layers')}<strong>Shelf 是空的</strong><span>可以把当前改动保存为补丁、Stash 全部改动，或导入外部 .patch 文件；放弃更改前也会在这里自动留下快照。</span></div>`
  }</div>`;
