# build 110 修复四：单张删除与帖子 JSON 的 localDeleted 语义

需求来源：build 110 真机日志结论之四。

## 1. 问题

历史页浏览器的删除面板提供「同时删除 Google Drive 上的备份」复选框，但只有勾选路径是完整的：

| 路径 | 现状 |
| --- | --- |
| 勾选 | `deleteDriveBackups` 删除 Drive 副本并删除 drive_upload.db 的 job 行；随后重建 posts JSON，该项自然消失。✅ 已正确 |
| 不勾选 | 只删本地记录，Drive 副本与 posts JSON 都不动。JSON 中该项仍表现为「本地存在」，与事实不符。❌ |

要求：**Drive 上的每个文件都要能在 JSON 中找到对应项**——不勾选时 JSON 保留这一项并标记 `localDeleted=true`（附删除时间），以后恢复时由用户决定是否恢复。

## 2. 行为规格

删除帖子中的一张图（浏览器单删 / 多选批删共用同一入口 `_deleteTargets`）：

1. **勾选「同时删除 Google Drive 上的备份」**
   - 删除该文件（含 xmp 边车 / Live 配对视频）的 Drive 副本；
   - 删除 drive_upload.db 中对应 job 行；
   - 重建 `posts/<platform>_<postId>.json`，`files` 数组不再包含这一项；
   - 该帖最后一个文件也删掉时，posts JSON 一并从 Drive 移除（现有 `NativePostJsonBuilder` 空文件返回 null 的语义）。
2. **不勾选**
   - Drive 副本保留；
   - job 行保留（`state=done`、`driveFileId`、`md5` 全部不动），仅新增本地删除标记；
   - 重建 posts JSON，`files` 数组仍包含这一项，且带 `localDeleted: true` 与 `localDeletedAt: <epoch ms>`。

两种本地删除模式（「仅删除记录」/「同时删除相册文件」）都视为本地删除：应用记录中该项已被删除，是否触碰 Drive 只由复选框决定。

**边界决策（明确记录）：**

- **撤销「仅删除记录」**：撤销只恢复本地 history 记录，不清除 `localDeleted` 标记、不重写云端 JSON。理由：JSON 描述的是「这次删除操作发生」这一事实，撤销是纯本地行为；用户重新下载该文件或再次入队上传时，新 job 行以 `CONFLICT_REPLACE` 整行覆盖，`local_deleted_at` 回到 NULL，标记自动清除。
- **整帖删除**（`onDeleteDrivePost`）：行为不变。勾选删 Drive 时连 posts JSON 一起删；不勾选时 Drive 与 JSON 原样保留（每个文件仍能在 JSON 中找到，无需逐项标记）。
- **无 Drive 备份的帖子**：复选框本就不显示，回调直接跳过，无副作用。
- **重新下载 / 重新备份被标记的文件**：新任务覆盖旧行，标记清除，JSON 重建后该项回到正常状态。

## 3. 数据模型

### drive_upload.db v5 → v6

`drive_upload_jobs` 新增列：

```sql
ALTER TABLE drive_upload_jobs ADD COLUMN local_deleted_at INTEGER;
-- NULL = 未本地删除；非 NULL = 本地删除时间（epoch ms）
```

- `DriveUploadJob` 增加 `localDeletedAt: Long? = null`；`upsertJob` / `cursorToJob` / `createJobsTable` / `onUpgrade` 同步。
- 新增 `DriveJobStore.markLocalDeleted(assetIds, deletedAt): Int`——**定向 UPDATE** 而不是整行 upsert，避免与调度器的并发状态迁移互相覆盖；接口方法带默认空实现，测试 Fake 不受影响。
- 迁移对 v1~v5 的所有旧库生效（`oldVersion < 6` 分支）。

### posts JSON schema（向后兼容）

`files[]` 元素在标记时追加两个字段，未标记的元素不变：

```json
{
  "itemIndex": 1,
  "role": "main",
  "assetId": "xhs:p1#1:main",
  "driveFileId": "drv_…",
  "fileName": "f1.jpg",
  "mime": "image/jpeg",
  "size": 1024,
  "md5": "…",
  "localDeleted": true,
  "localDeletedAt": 1712345678901
}
```

`NativePostJsonBuilder.build` 的过滤条件不变（`kind=media`、`state=done`、`driveFileId` 非空）——被标记的行仍是 done 行，所以「全帖都被本地删除但云端仍在」时 JSON 依然存在并列出全部文件，满足「每个 Drive 文件都能在 JSON 中找到」。

## 4. 通道契约

MethodChannel `easysave/drive` 新增方法：

```
markLocalDeleted { assetIds: List<String> } -> { marked: Int }
```

处理逻辑（Kotlin，IO 协程）：
1. `store.markLocalDeleted(assetIds, now)` 定向更新 DB；
2. 同步 `scheduler.jobs` 内存副本（`copy(localDeletedAt = now)`）——调度器后续的状态迁移（如 reconcile → cloud_missing）从内存副本整行持久化，不同步会把标记冲掉；
3. 返回实际标记的行数（未知 assetId 返回 0，不报错）。

**不在 handler 内重建 JSON**：与 `deleteDriveBackups` 保持同一模式——JSON 重建由 Dart 调用方随后发起（`upsertPostJsonFor` → `enqueuePostJson`，原生从 drive_upload.db 重新生成），保证两条路径的写盘时机一致。

Dart 侧 `DriveUploadService.markLocalDeleted(List<String> assetIds) -> int`。

## 5. UI 接线

`GalleryBrowserPage.onDeleteDriveItems` 签名从
`Future<void> Function(List<GalleryBrowserItem>)` 改为
`Future<void> Function(List<GalleryBrowserItem>, {required bool deleteDriveBackup})`。

`_deleteTargets` 的触发条件从 `if (choice.deleteDriveBackup)` 改为 `if (widget.hasDriveBackup)`（复选框只在有备份时显示，语义不变），勾选状态作为参数传入：

```
onDeleteDriveItems(items, deleteDriveBackup: choice.deleteDriveBackup)
```

`history_page.dart` 的回调分支：

```
if (deleteDriveBackup) {
  await DriveUploadService.deleteDriveBackups(assetIds);   // Drive 副本 + job 行都删
} else {
  await DriveUploadService.markLocalDeleted(assetIds);      // 只打标记
}
await DriveBackupCoordinator.instance.upsertPostJsonFor(...);  // 两条路径都重建 JSON
await DriveBackupCoordinator.instance.refresh();
```

assetIds 收集沿用现有逻辑（`assetIdsForFile`：main + xmp，Live 配对按 itemIndex 匹配）。

## 6. 测试

| 层 | 文件 | 用例 |
| --- | --- | --- |
| Kotlin | `NativePostJsonBuilderTest` | 不勾选：被标记项仍在 `files` 中且带 `localDeleted=true` / `localDeletedAt`，未标记项无该字段；勾选：job 行删除后该项从 `files` 消失，最后一项删掉后 JSON 整体为 null |
| Kotlin | `DriveUploadStoreMigrationTest` | v5 → v6 迁移：列出现、已有行 `localDeletedAt=NULL`；`markLocalDeleted` 后 `driveFileId`/`state=done` 原样保留；未知 assetId 返回 0 |
| Dart | `drive_build110_baseline_test` | `markLocalDeleted` 契约：方法名、`assetIds` 参数、`marked` 返回值 |
