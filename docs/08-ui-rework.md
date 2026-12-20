# Knit 交互与界面整改说明

本次整改依据「界面组织与常用性」审查清单完成，目标不是统一中英文，而是让**高频操作直接可见、低频操作收进菜单或 tooltip、重复入口合并、危险操作作用范围明确**。不常用功能保留简洁中文说明即可，不再到处中英并排。

所有截图均使用离线 UI 夹具（`web/test/harness.html`，1440×900）生成；整改前截图与整改后截图使用同一夹具与数据。真实宿主交互仍需在应用内逐项验收。

## 1. 核心页面前后对比

### 1.1 Log（提交历史）

| 整改前 | 整改后 |
| --- | --- |
| ![Log 整改前](assets/ui-rework/before-log.png) | ![Log 整改后](assets/ui-rework/after-log.png) |

主要变化：
- 提交信息搜索固定在左侧，增加 `⌘F` 快捷键提示；右侧低频 Reflog/Worktree 合并为「工具」菜单。
- 筛选只常驻「范围 / 作者 / 时间」，「路径 / Pickaxe」收进「更多筛选」，启用后才显示对应激活 chip；筛选区从多行压缩为一行。
- 详情标题行的「全页 diff」与「更多操作」并列，提交级操作（Cherry-pick / Revert / 导出补丁 / Rebase / Reset）不再只靠右键和一行提示。
- 对比/多选提示写明 `⌘/Shift 点击多选`；底部去掉内部耗时 `12 ms`；quick-changes 显示「已暂存 2/6」。
- 侧栏顶部保留「全部 Fetch / 新建」，重扫、添加目录、根目录规则收进「更多」。
- 仓库行 hover 增加 `⋯` 更多操作入口；底部终端收起后只保留「终端 + 展开提示」。
- 顶栏命令入口从宽大的伪输入框缩为紧凑「命令 ⌘K」按钮；右侧不再重复冲突/改动统计。
- 提交信息搜索与仓库搜索各有快捷键提示（`⌘F` / `⌘P`）。

### 1.2 Changes（工作区更改）

| 整改前 | 整改后 |
| --- | --- |
| ![Changes 整改前](assets/ui-rework/before-changes.png) | ![Changes 整改后](assets/ui-rework/after-changes.png) |

主要变化：
- 文件树拆分为「已暂存 / 未暂存」两个分组，部分暂存文件不再混在同一棵树里。
- 移除含义模糊的「全选」复选框，改为分组内「全部暂存 / 全部取消暂存」。
- 「放弃更改」按钮根据当前选择显示为「放弃所选更改」或「放弃全部未暂存更改」，并带作用范围 tooltip。
- Changes 头部移除重复的分支 pill 和高影响、与 Shelf 重复的 Stash 按钮，只保留主要操作「全页 Diff」及提示。
- Diff 工具栏移除重复的展开按钮，将「忽略空白 / Blame / 打开」归为次级工具组，显示操作提示（行号选行 / Shift 连选 / Alt 跳转）；「忽略空白」变为明确的开关样式。
- 未跟踪说明改为「未被 .gitignore 忽略」；标题改为中文「工作区更改」。

### 1.3 Merge（冲突合并）

| 整改前 | 整改后 |
| --- | --- |
| ![Merge 整改前](assets/ui-rework/before-merge.png) | ![Merge 整改后](assets/ui-rework/after-merge.png) |

主要变化：
- 顶部操作按工具组拆分：自动解决/批量采用一组，上一处/下一处导航一组；「同步滚动」改为带状态点的开关样式。
- 文案统一为「当前分支 · HEAD / 合入分支 · Theirs / 结果」，去掉重复的中英并排（如「当前分支 · Yours（HEAD）」）。
- 块内按钮简化为「采用当前分支 / 采用合入分支 / 两侧都保留」。

### 1.4 分支管理弹窗

| 整改前 | 整改后 |
| --- | --- |
| ![分支管理整改前](assets/ui-rework/before-branches.png) | ![分支管理整改后](assets/ui-rework/after-branches.png) |

主要变化：
- 新建分支表单默认折叠为「+ 新建分支」按钮，分支列表与搜索置于最上方。
- 行内主操作保留「切换」或「检出并跟踪」，合并/变基/重命名/删除收进行尾 `⋯` 菜单。
- 标签页统一为「分支 / 标签 / 远端」，标题改为「分支管理」。

## 2. 其他整改后界面

### 2.1 设置（原根目录弹窗已合并）

![设置](assets/ui-rework/after-settings.png)

- 根目录、附加目录、扫描深度、排除目录、常用排除 chips、已从列表排除的仓库全部合并进「应用设置 → 工作区与扫描」。
- 侧栏根目录行、侧栏「更多 → 根目录与扫描规则」都直接打开设置并定位到该分区。
- 弹窗顶部重复的「关闭」按钮移除，仅保留底部「取消 / 保存设置」；底部提示「修改仅在点击保存设置后写入」。

### 2.2 Reflog（按记录选择 + 底部统一操作）

![Reflog](assets/ui-rework/after-reflog.png)

- 列表行只负责选择回退目标，三栏回退按钮（Soft / Mixed / Hard）不再在每行重复。
- 底部固定显示「回退目标」与一次模式选择；模式说明保留在顶部图例，工具提示补充 git reset 影响范围。

### 2.3 Shelf（补丁 / Stash / 快照）

![Shelf](assets/ui-rework/after-shelf.png)

- 顶部说明三种来源的区别。
- Stash 行的「应用」为主按钮，「应用并移除」为次级按钮；「查看差异」改为「补丁摘要」并说明是 `git apply --stat` 统计。

### 2.4 命令面板（分组）

![命令面板](assets/ui-rework/after-palette.png)

- 按「常用 / 工作区 / 历史与恢复 / 危险操作」分组；搜索过滤时隐藏空分组。
- 未选仓库时隐藏仓库级命令，只保留可执行的全局命令。

### 2.5 Rebase（单一排序方式）

![Rebase](assets/ui-rework/after-rebase.png)

- 移除拖拽把手与拖拽事件，只保留 ↑/↓ 按钮排序，提示文案同步更新。

### 2.6 Worktree / Console

![Worktree](assets/ui-rework/after-worktree.png)

![Console](assets/ui-rework/after-console.png)

- Worktree 沿用中文说明，术语与按钮名称保持一致。
- Console 说明与实际读取路径一致（优先内置 Git 读取，失败回退 git CLI；写操作走 git CLI）。

### 2.7 终端

![终端](assets/ui-rework/after-terminal.png)

- 收起态只保留「终端」与展开快捷键；展开且存在会话时才显示清屏按钮（橡皮擦图标）。
- 上下文只显示「仓库名 · 分支」，tooltip 说明终端启动目录为仓库根目录。

## 3. 清单逐项对照（1–29）

| 编号 | 原问题 | 整改后 | 主要位置 |
| --- | --- | --- | --- |
| 1 | 低频功能占据主界面，主次层级不清 | Log 顶部只留搜索 + 基础筛选 + 工具菜单；Changes 移除 Stash；低频筛选收进「更多筛选」；命令面板缩为紧凑按钮并分组 | `shell.ts`、`views/log.ts`、`views/changes.ts`、`views/popover.ts`、`styles/06-v04-features.css` |
| 2 | 根目录/扫描设置有两套入口 | 合并进设置弹窗「工作区与扫描」，根目录行/侧栏菜单定位到该分区；独立根目录弹窗及相关草稿逻辑移除 | `views/settings.ts`、`controllers/modals-blame.ts`、`controllers/events.ts`、`controllers/actions.ts` |
| 3 | 命令面板像输入框但实际是弹层；列表平铺 | 顶栏改为紧凑「命令 ⌘K」；面板按常用/工作区/历史与恢复/危险操作分组，过滤隐藏空组 | `shell.ts`、`views/popover.ts`、`controllers/events.ts` |
| 4 | 当前分支与改动数量多处重复 | Changes 头部移除分支 pill；顶栏右侧只保留操作进度/未选择仓库提示；改动入口保留 Changes 徽标 + Log 底部 quick-changes（可点击） | `views/changes.ts`、`render.ts` |
| 5 | 侧栏顶部四个按钮同权重 | 保留「全部 / 新建」，重扫、添加目录、根目录规则收进「更多」菜单 | `shell.ts`、`views/popover.ts`、`controllers/events.ts` |
| 6 | 分支切换与 Log 分支筛选混淆 | 筛选 chip 改名「范围」，弹层底部说明仅筛选历史范围、切换分支请用主区上方分支按钮 | `views/log.ts`、`views/popover.ts` |
| 7 | 仓库常用操作只在右键菜单 | 仓库行 hover 增加 `⋯` 按钮，打开同一右键菜单；原右键保留 | `views/sidebar.ts`、`controllers/events.ts` |
| 8 | `hand:xxx` / `wt` 无说明 | 工作树行与 hand 标记补充中文 title「工作树（Worktree）/ Hand 工作树」 | `views/sidebar.ts` |
| 9 | 提交操作完全藏在右键 | 详情标题行增加可见「更多操作」按钮复用提交菜单，移除长句提示；右键仍可用 | `views/details.ts`、`controllers/actions.ts` |
| 10 | Log 头部工具/筛选层级过重 | Reflog/Worktree 收进「工具」菜单；常驻 范围/作者/时间，路径/Pickaxe 收进「更多筛选」，激活时显示 chip；筛选单行展示 | `shell.ts`、`views/log.ts`、`views/popover.ts` |
| 11 | 「全页 Diff」两个入口 | 移除 Diff 工具栏展开图标，保留详情/Changes 头部带文字的「全页 diff / 全页 Diff」 | `views/diff.ts`、`views/details.ts`、`views/changes.ts` |
| 12 | footer 显示内部耗时 `12 ms` | 从 Log footer 移除 | `views/log.ts` |
| 13 | 多选对比/批量发现性不足 | footer 提示完整显示 `⌘/Shift 点击多选`；保留选中后的对比 banner 主按钮 | `views/log.ts` |
| 14 | 父提交超出已加载页被静默禁用 | 父提交按钮始终可点击；未加载时自动继续加载（最多 30 页）并跳转，筛选状态下提示先清除筛选，无法找到时 toast 说明 | `views/details.ts`、`controllers/actions.ts` |
| 15 | quick-changes `2/6` 含义不明 | 改为「查看并提交 已暂存 2/6」 | `views/log.ts` |
| 16 | 提交信息搜索无快捷键提示 | 搜索框显示 `⌘F`/`Ctrl+F` 提示，新增快捷键聚焦并全选；README 快捷键表同步更新 | `shell.ts`、`controllers/events.ts`、`README.md` |
| 17 | 缺少已暂存/未暂存分区 | 文件树分为「已暂存 / 未暂存」两组，未跟踪文件作为未暂存子区；部分暂存文件按所属组显示 | `views/changes.ts`、`styles/06-v04-features.css` |
| 18 | 「放弃更改」作用范围不明确 | 根据选中状态显示「放弃所选更改 / 放弃全部未暂存更改」，tooltip 说明具体路径或范围 | `views/changes.ts` |
| 19 | 「全选」复选框实际是全部暂存/取消暂存 | 移除复选框，改为分组头「全部暂存 / 全部取消暂存」按钮 | `views/changes.ts`、`controllers/actions.ts` |
| 20 | Changes 头部 Stash 权重过高且与 Shelf 重复 | 从 Changes 头部移除，仅保留 Shelf 中的 Stash 入口 | `views/changes.ts` |
| 21 | Diff 工具栏密集、主次不清 | 忽略空白/Blame/打开归为次级工具组；忽略空白变为开关样式并显示 aria-pressed；模式切换保留右侧 | `views/diff.ts`、`styles/06-v04-features.css` |
| 22 | 行级操作无可见提示 | Diff 工具栏显示「点行号选行 · Shift 连选 · Alt+↑↓ 跳转」（非工作区 diff 显示 Alt 跳转提示，窄屏自动隐藏） | `views/diff.ts` |
| 23 | 分支弹窗新建表单常驻，行操作五按钮同权重 | 列表优先，新建表单折叠为按钮；主操作切换/检出并跟踪，其余收进 `⋯` 菜单；标签/远端名称中文化 | `views/branch.ts`、`controllers/branch-remote.ts`、`controllers/events.ts`、`controllers/actions.ts` |
| 24 | Reflog 每行重复三个回退按钮 | 行点击选中，底部统一显示目标与 Soft/Mixed/Hard 三个按钮；顶部保留模式说明 | `views/reflog.ts`、`controllers/events.ts`、`controllers/modals-blame.ts` |
| 25 | Merge 顶部按钮过多、开关与动作混排 | 分组为批量操作组、冲突导航组、同步滚动开关、编辑结果；主操作保留右侧；文案去重 | `views/merge.ts`、`controllers/stage-merge.ts`、`styles/06-v04-features.css` |
| 26 | Shelf Stash 行两个近义主按钮 | 「应用」为主按钮，「应用并移除」为次级按钮并保留 git stash pop tooltip | `views/shelf.ts` |
| 27 | 终端收起仍显示上下文/清屏；清屏图标像刷新；上下文与实际目录不符 | 收起态只保留「终端」与展开快捷键；展开且存在会话时才显示清屏（改为橡皮擦图标）；上下文改为仓库名 · 分支并提示终端启动目录 | `views/terminal.ts`、`render.ts`、`shell.ts`（新增橡皮擦图标） |
| 28 | 设置弹窗头部「关闭」与底部「取消」重复 | 移除头部关闭按钮，仅保留底部取消/保存；保存失败时保留当前输入不重绘丢失 | `views/settings.ts`、`controllers/modals-blame.ts` |
| 29 | Rebase 同时提供拖拽与 ↑↓ 两套排序 | 移除拖拽列、拖拽事件和把手，仅保留 ↑/↓ 按钮，提示文案同步 | `views/rebase.ts`、`render.ts` |

## 4. 验证

- 前端：`bun test` 14 项通过；`bun run build` 与 `tsc --noEmit` 通过。
- 静态检查：`./scripts/check.sh` 通过（版本一致性、前端、Nim 多平台 `nim check`）。
- 宿主测试：`tests/test_all.nim`（`-d:knitNoLibgit2`）通过，包含 Log 作者/时间/提交信息过滤回归测试。
- 截图：通过离线夹具在 1440×900 下重新生成 Log、Changes、Merge、Branches、Settings、Reflog、Shelf、命令面板、Rebase、Worktree、Console、终端截图并存放在 `docs/assets/ui-rework/`；`web/test/harness.html` 增加了仅供截图/测试使用的 `#shelf`、`#settings`、`#reflog`、`#worktree`、`#rebase`、`#palette`、`#terminal` 路由。README 引用的 `docs/assets/*.png` 已同步替换为同一夹具生成的最新界面截图。
- macOS 构建：`scripts/build-macos-app.sh` 全部步骤通过，生成 `dist/Knit.app` 与 `dist/Knit-macos-arm64.dmg`，冒烟启动通过，签名校验通过。
  说明：构建时本机 git 访问 GitHub 出现 TLS 错误，`nimble install -d` 无法联网；由于 Nimi 已固定在本地 Nimble 缓存且 `nimble.paths` 可用，本次使用现有缓存完成 Nim 编译，构建脚本其余步骤（打包、签名、冒烟、DMG）正常执行。
- 相关改动已随 UI 整改提交。
