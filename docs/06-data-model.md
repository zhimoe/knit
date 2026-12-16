# 数据模型和存储

## 1. 仓库标识

[types.nim](../src/knit/types.nim) 将路径分隔符统一为正斜杠，去掉非根路径末尾的斜杠。Windows 再按 ASCII 转小写。repoId 取该路径 SHA-1 的前 12 个十六进制字符。移动目录后 ID 可能变化，旧草稿不会自动关联。不同工作树有各自路径。

## 2. 接口类型

以宿主的序列化函数和各服务返回值为准，前端对应 [types.ts](../web/src/types.ts) 和 [api.ts](../web/src/api.ts)。Diff 行的 hl 使用 JavaScript UTF-16 偏移，cr、noEol 参与补丁重建。修改接口时同时更新两端和 [IPC 测试](../tests/test_ipc.nim)。

## 3. 数据分布

[store.nim](../src/knit/store.nim) 的 dataDir 依次检查 KNIT_DATA_DIR、NIMI_DATA_DIR、便携模式或程序旁可写的 data 目录，最后使用 Windows 的 appDataDir("knit") 或其他平台的 getConfigDir()/knit。

| 位置 | 内容和生命周期 |
|---|---|
| 数据目录中的 settings.json、state.json | 用户设置和窗口、抽屉尺寸的持久化结构 |
| index.json | 扫描和状态缓存，可重新扫描生成，含仓库明文路径 |
| blobs/*.json | 大 Diff 的完整内容，可能包含未提交代码。启动和写入新大 Diff 时尝试清理超过 10 分钟的文件，退出后可能残留 |
| logs/knit.log | 滚动日志，对传入的仓库路径和部分令牌模式做脱敏。分享日志前仍应检查 |
| 仓库 Git 目录中的 knit/shelf/ | 本地补丁文件。stash 和快照另存于 Git 对象与引用，见[恢复边界](04-git-layer.md#8-保护和恢复) |
| WebView localStorage | 草稿、提交消息历史和部分界面偏好 |

指定 KNIT_DATA_DIR 可隔离宿主配置和缓存。它不会重定向目标仓库内的写操作，也不能据此假设 WebView 存储已隔离。

## 4. 设置

初次启动根目录为空。以下为可合并到 settings.json 的示例，路径需换成本机目录。

```json
{
  "schemaVersion": 2,
  "root": "/work/projects",
  "extraRoots": [],
  "scanDepth": 2,
  "protectedBranches": ["main", "master"],
  "confirmDangerous": true
}
```

旧版 schema 迁移时深度 4 调整为 2，v2 显式设置的 4 会保留。字段默认值和读写规则分别见 defaultSettings、loadSettings 和 toJson。

## 5. 索引

index.json 自有 schemaVersion 1。保存 root、scanDepth、excludeGlobs、scannedAt、dirMtimes、dirSubdirs 和 repos。缓存用于首屏和目录复用，Git 的索引文件仍由 Git 管理。

## 6. 草稿

[draft.ts](../web/src/draft.ts) 按 `knit.draft.<repoId>` 保存文本及时间，按 `knit.ui.<repoId>` 保存界面状态。消息历史使用共享键 `knit.msgHistory`。清理 WebView 数据前先另存需要保留的草稿。
