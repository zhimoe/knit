// Draggable layout splitters with localStorage persistence.

import { lsDel, lsGet, lsSet } from './state';

// --- draggable panel splitters --------------------------------------------

export function restoreSplitterSizes(): void {
  const ws = document.getElementById('workspace');
  const contentArea = document.getElementById('contentArea');
  const details = document.getElementById('details');
  const changesBody = document.getElementById('changesViewBody');
  const mainContent = document.getElementById('mainContent');

  const sw = lsGet('knit.split.sidebar');
  if (ws && sw) ws.style.setProperty('--sidebar-w', sw);
  const dw = lsGet('knit.split.details');
  if (contentArea && dw) contentArea.style.setProperty('--details-w', dw);
  const ch = lsGet('knit.split.changesH');
  if (details && ch) details.style.setProperty('--changes-h', ch);
  const tw = lsGet('knit.split.treeW');
  if (changesBody && tw) changesBody.style.setProperty('--tree-w', tw);
  const th = lsGet('knit.split.termH');
  if (mainContent && th) mainContent.style.setProperty('--term-h', th);
}

export function bindSplitters(): void {
  const clamp = (v: number, min: number, max: number): number => Math.max(min, Math.min(max, v));

  document.addEventListener('pointerdown', (event) => {
    const target = event.target as HTMLElement | null;
    if (!target) return;

    const sidebarSplit = target.closest<HTMLElement>('#sidebarSplitter');
    const paneSplit = target.closest<HTMLElement>('#paneSplitter');
    const detailsSplit = target.closest<HTMLElement>('#detailsSplitter');
    const changesSplit = target.closest<HTMLElement>('#changesSplitter');
    const termSplit = target.closest<HTMLElement>('#termSplitter');

    const splitter = sidebarSplit || paneSplit || detailsSplit || changesSplit || termSplit;
    if (!splitter) return;
    event.preventDefault();

    const isHorizontal = Boolean(detailsSplit || termSplit);
    const bodyCls = isHorizontal ? 'resizing-v' : 'resizing-h';
    document.body.classList.add(bodyCls);
    splitter.classList.add('active');

    const onMove = (e: PointerEvent): void => {
      if (sidebarSplit) {
        const ws = document.getElementById('workspace');
        if (!ws) return;
        const rect = ws.getBoundingClientRect();
        const w = clamp(Math.round(e.clientX - rect.left), 180, Math.min(440, rect.width - 420));
        ws.style.setProperty('--sidebar-w', `${w}px`);
        lsSet('knit.split.sidebar', `${w}px`);
      } else if (paneSplit) {
        const area = document.getElementById('contentArea');
        if (!area) return;
        const rect = area.getBoundingClientRect();
        const w = clamp(Math.round(rect.right - e.clientX), 340, Math.max(360, rect.width - 340));
        area.style.setProperty('--details-w', `${w}px`);
        lsSet('knit.split.details', `${w}px`);
      } else if (detailsSplit) {
        const details = document.getElementById('details');
        const meta = details?.querySelector<HTMLElement>('.commit-meta');
        if (!details) return;
        const rect = details.getBoundingClientRect();
        const metaH = meta ? meta.getBoundingClientRect().height : 0;
        const h = clamp(Math.round(e.clientY - rect.top - metaH), 84, Math.max(120, Math.round((rect.height - metaH) * 0.68)));
        details.style.setProperty('--changes-h', `${h}px`);
        lsSet('knit.split.changesH', `${h}px`);
      } else if (changesSplit) {
        const body = document.getElementById('changesViewBody');
        if (!body) return;
        const rect = body.getBoundingClientRect();
        const w = clamp(Math.round(e.clientX - rect.left), 220, Math.max(260, Math.round(rect.width * 0.62)));
        body.style.setProperty('--tree-w', `${w}px`);
        lsSet('knit.split.treeW', `${w}px`);
      } else if (termSplit) {
        const main = document.getElementById('mainContent');
        if (!main) return;
        const rect = main.getBoundingClientRect();
        const h = clamp(Math.round(rect.bottom - e.clientY), 150, Math.max(180, Math.round(rect.height * 0.68)));
        main.style.setProperty('--term-h', `${h}px`);
        lsSet('knit.split.termH', `${h}px`);
      }
    };

    const onUp = (): void => {
      document.body.classList.remove(bodyCls);
      splitter.classList.remove('active');
      window.removeEventListener('pointermove', onMove);
      window.removeEventListener('pointerup', onUp);
      window.removeEventListener('pointercancel', onUp);
    };

    window.addEventListener('pointermove', onMove);
    window.addEventListener('pointerup', onUp);
    window.addEventListener('pointercancel', onUp);
  });

  document.addEventListener('dblclick', (event) => {
    const target = event.target as HTMLElement | null;
    if (!target) return;
    if (target.closest('#sidebarSplitter')) {
      document.getElementById('workspace')?.style.removeProperty('--sidebar-w');
      lsDel('knit.split.sidebar');
    } else if (target.closest('#paneSplitter')) {
      document.getElementById('contentArea')?.style.removeProperty('--details-w');
      lsDel('knit.split.details');
    } else if (target.closest('#detailsSplitter')) {
      document.getElementById('details')?.style.removeProperty('--changes-h');
      lsDel('knit.split.changesH');
    } else if (target.closest('#changesSplitter')) {
      document.getElementById('changesViewBody')?.style.removeProperty('--tree-w');
      lsDel('knit.split.treeW');
    } else if (target.closest('#termSplitter')) {
      document.getElementById('mainContent')?.style.removeProperty('--term-h');
      lsDel('knit.split.termH');
    }
  });
}
