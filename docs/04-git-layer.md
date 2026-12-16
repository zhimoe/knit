# Git 执行与恢复边界

## 1. 选择后端

[gitops.nim](../src/knit/gitops.nim) 统一导出读写操作。[config.nims](../config.nims) 在非 Windows 平台通过 pkg-config 探测 libgit2，Windows 使用 LIBGIT2_PREFIX 等构建配置。`-d:knitNoLibgit2` 强制 CLI。已链接版本的部分查询可以回退到 CLI，动态库缺失导致的加载失败另需处理。

## 2. 子进程

[env.nim](../src/knit/env.nim) 排除 GIT_DIR、GIT_WORK_TREE、GIT_INDEX_FILE 和 GIT_PREFIX，设置 GIT_OPTIONAL_LOCKS=0 和 GIT_TERMINAL_PROMPT=1。可用 KNIT_GIT 指定程序。[runner.nim](../src/knit/git/runner.nim) 分开读取 stdout、stderr，默认超时 30 秒，调用方可覆盖，超时走进程树终止逻辑。网络操作依赖本机 Git 凭据配置。

## 3. 读取

1. [index.nim](../src/knit/index.nim) 扫描目录，跳过隐藏目录和排除项，找到仓库后停止普通递归。额外发现 `.knit/hands` 下的工作树。
2. [read_cli.nim](../src/knit/git/read_cli.nim) 分派查询。CLI 状态解析 porcelain v2 的 NUL 分隔记录，重命名需消费原路径。加速实现见 [gitlib](../src/knit/gitlib/)。
3. 历史查询包含分页、引用、路径与内容筛选。领先和落后数依赖本地上游引用，远端发生变化后需要 Fetch。
4. [diff.nim](../src/knit/diff.nim) 解析文件、块与行，生成高亮区间。大结果的传输见[架构 §3.2](03-architecture.md#32-大-diff)。
5. Blame 按行段请求，单次最多 2,000 行。相关入口见 [log_diff_svc.nim](../src/knit/services/log_diff_svc.nim)。

## 4. 写入

| 实现 | 操作及注意点 |
|---|---|
| [write_cli.nim](../src/knit/git/write_cli.nim) | 文件暂存与撤销、补丁应用、丢弃、提交、Reset、Cherry-pick、Revert、stash。提交消息通过 stdin 传入。提交成功后推送失败时应先查本地历史 |
| [branch_remote.nim](../src/knit/git/branch_remote.nim) | 分支与远端、上下游同步、标签、工作树、Clone 和 Init。强推使用 force-with-lease |
| [rebase.nim](../src/knit/git/rebase.nim) | 交互式变基计划、编辑脚本和中间状态。中断后先检查正在进行的操作 |
| [merge.nim](../src/knit/merge.nim) | 文本冲突解析和结果写回，再执行暂存。二进制选边见 write_cli |

Git 操作以系统 Git 为主，合并结果、补丁和部分工作区文件也由宿主直接写入或删除。

## 5. 路径与编码

路径比较与仓库标识见[数据模型](06-data-model.md)。CLI 输出进入 JSON 前处理无效 UTF-8，显示文本可能有替换字符。补丁回归需覆盖 CRLF、缺末尾换行、中文、重命名和文件增删。

## 6. 锁

服务层使用[分段写锁](03-architecture.md#2-线程和并发)。启用 retryLock 的命令遇到锁竞争时按 50、150、400 ms 退避。多步写入可能只完成部分步骤，失败后重新检查索引和工作区。

## 7. 错误

[common.nim](../src/knit/services/common.nim) 根据超时标记和错误文本区分 timeout、notRepo、busy、auth、conflict 等。匹配依赖输出措辞，诊断时同时查看 Console 和 Git 状态。

## 8. 保护和恢复

默认保护 main 和 master，服务层对强推、删除分支、重命名本地分支等进行检查。保护名单无法阻止所有历史改写。

| 机制 | 能恢复什么 | 关键限制 |
|---|---|---|
| Reflog、refs/knit/before-* | 先前提交位置 | 未提交内容不在 HEAD 中，已有 HEAD 时书签写入失败会中止受保护操作 |
| refs/knit/snapshots/* | stash create 保存的已跟踪和索引改动 | 依赖引用成功写入。未跟踪文件不包含在内 |
| 主动 stash push | 包括未跟踪文件 | 使用 --include-untracked，忽略文件需另存 |
| Shelf 补丁 | 补丁所记录的差异 | 应用时可能冲突，无法替代完整备份 |

**丢弃与硬重置前请另存重要文件。** 硬重置预检会拦截与目标树冲突的未跟踪和忽略路径。放弃更改时，宿主核对确认框列出的直接删除集合。未跟踪文件及首次提交前的更改没有快照。遇到误操作先停止写入，检查 Shelf、`git reflog` 和 `git for-each-ref refs/knit`。具体失败条件见[复现记录](01-product.md)。
