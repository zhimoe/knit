# `web/src` — Frontend Module Boundaries

Hand-written TypeScript + vanilla DOM frontend with an [offline harness](../test/harness.html) (zero runtime UI framework, strict TypeScript with `noUnusedLocals` / `noUnusedParameters`).

## Dependency DAG (Bottom → Top)

1. **Bridge & Pure View Renderers**
   - `nimi-runtime.ts`, `nimi-generated.ts`, `api.ts`: Nimi IPC bridge, streaming/cancellation (`AbortSignal`), chunked diff reassembly (`/blobs/<token>.json`), and real-time `window.nimi.on` event bridge.
   - `types.ts`: Wire TypeScript interfaces mirroring `src/knit/types.nim`.
   - `draft.ts`, `graph.ts`, `shell.ts`: Per-repo commit draft/UI `localStorage` helpers, Bezier commit lane layout, and static shell mount.
   - `views/*.ts`: Pure HTML template renderers per UI surface (`sidebar`, `log`, `details`, `diff`, `fulldiff`, `changes`, `merge`, `branch`, `rebase`, `worktree`, `blame`, `reflog`, `repo-modal`, `settings`, `shelf`, `console`, `terminal`, `popover`, `contextmenu`, `icons`, `util`).

2. **State, Feedback, Layout & Region Orchestration**
   - `state.ts`: `AppState` store, `localStorage` wrappers, abort/token guards, and pure state selectors.
   - `ui-feedback.ts`: Toast notifications, anchored popovers, and Porcelain Light / Slate Dark theme toggling.
   - `splitters.ts`: Draggable panel resizers with double-click reset.
   - `terminal-session.ts`: Terminal tab/session lifecycle (add/switch/close tabs, start/stop PTY sessions, repo-switch reset).
   - `terminal-xterm.ts`: Persistent per-tab xterm.js instances, raw-byte input/output bridge, FitAddon resize handling.
   - `render.ts`: Modal lifecycle (`renderModal`, `askConfirm`) and top-level region update functions (`render`, `renderLogArea`, `renderDetailsArea`, `renderChangesArea`, etc.).

3. **Domain Controllers (`controllers/`)**
   - `loader.ts`: Repo selection, cached-then-live scan/status, paginated log, abortable commit/workdir diff loading, and tab/full-diff navigation.
   - `stage-merge.ts`: File/hunk/line staging & discarding, commit submission, and 3-pane / binary conflict resolution.
   - `branch-remote.ts`: Fetch/pull/push, branch/tag/remote modals, multi-commit range compare, and batch cherry-pick.
   - `modals-blame.ts`: Settings, Reflog, Clone/Init, interactive Rebase, Worktrees, and segmented Blame.
   - `terminal.ts`: Built-in terminal host-event bridge (`term:started` / `term:data` / `term:exit`) and drawer actions.
   - `actions.ts` & `events.ts`: Context menus, command palette actions, `data-action` / `data-act` handlers, and global DOM/keyboard event delegation.

4. **Entrypoint & Cascade-Ordered Styles**
   - `main.ts`: Boot sequence (`Shell.getState` → `Repo.cached` → `Shell.ready` → `Repo.scan` → `Repo.status`) and error hooks.
   - `styles/01..06-*.css`: Concatenated in **exact numeric order** into `dist/styles/app.css` by `web/build.mjs`. Never reorder layers, as CSS cascade specificity depends on this exact sequence.

## Independent Verification

```sh
(cd web && bun test && bun run build && bunx -p typescript tsc --noEmit)
node scripts/shot.mjs --target web/test/harness.html --out /tmp/shots --hash "" --hash changes --hash merge --hash branches
```
