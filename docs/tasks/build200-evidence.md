# build 200 验证记录

## 找回备份记录时比对 MD5

对账、以及从云端恢复历史记录时，只要手机上还有对应文件，就先比较，再决定是否算“已备份”：

| 情况 | 处理 |
|---|---|
| 大小不同 | 不读文件，直接标记 `local_smaller` 或 `local_larger` |
| 大小相同 | 标记 `pending_check`（界面显示“待核对”），后台计算 MD5 |
| MD5 相同 | 改为已备份 |
| MD5 不同 | 标记 `local_md5`，不上传 |
| 手机上没有文件 | 没有可比较的内容，按已备份处理 |
| Drive 没有提供 MD5 | 只能比较大小，按已备份处理 |

- `DriveAdoptionCheck` 逐个处理，先图片后视频。电量不高于 15% 且没有充电时暂停，每分钟再看一次。
- 每个结果立即写入数据库。进程被杀后，下次对账结束时继续处理剩下的。
- 读过的 MD5 连同大小和修改时间存在 `drive_upload.db` 的 `local_md5` 表。文件没有变化时不再读取。
- 读取失败的文件保持“待核对”，下次再试。
- “待核对”的文件不重复上传，不参与“全部重试”，仍列入帖子数据。
- 只对新找回的记录生效。以前版本已经找回并记为已备份的记录不会重新核对，自动释放前仍会比对 MD5。补做核对已记入 v1.20 技术债。

日志：`adoption_check total= same= differs= read= failed= ms=`，只有数量。

## 旧备份的差异

`scan_end` 增加 `gap=`，按类型和本地比云端小多少计数：`under_10k`（小于 10 KB）、`10k_1m`（10 KB 到 1 MB）、`over_1m`（大于 1 MB）。200 手机日志（2026-12-24）的结果是 11 个全部为视频，分辨率都与云端相同：

| 类型 | 小于 10 KB | 10 KB 到 1 MB | 大于 1 MB |
|---|---|---|---|
| 图片 | 0 | 0 | 0 |
| 视频 | 0 | 6 | 5 |

没有小于 10 KB 的差异，不像只改了元数据，更像视频被重新编码。这是按大小推断，没有比较编码内容。

本地分辨率更低时原因代码为 `local_lower`，只有它提示可能被压缩替换。

## “待释放内容”的加载

改动前（199 手机日志）：扫描候选 16.4 到 17.2 秒，逐项核对约 29 秒，全部结束后才显示内容，合计约 46 秒。这是后台检查的耗时，页面走同一流程。

200 先读取上次保存的结果，不访问相册和 Drive，再边扫描边更新。日志 `list_first source=stored|scan ms=` 是从进入页面到显示第一批内容的时间，`list_complete ms=` 是全部更新完的时间。

200 手机日志（2026-12-24，两次打开，都有上次的结果）：

| | 199 | 200 第一次 | 200 第二次 |
|---|---|---|---|
| 显示第一批内容 | 约 46 秒 | 283 毫秒 | 291 毫秒 |
| 全部更新完 | 约 46 秒 | 35.5 秒 | 34.9 秒 |

第一次没有保存结果时的耗时没有手机数据。

用上次的结果直接释放是安全的：释放前仍会逐批重新核对，内容有变化的跳过。

## 经批准修改的既有测试

| 测试 | 修改前 | 修改后 |
|---|---|---|
| `DriveChangesReconcilerTest`：`baseline adopts drive only files back to done`，改名为 `baseline adopts drive only files and compares them before they count as done` | 状态 `DONE`，原因 `adopted` | 状态 `SKIPPED`，原因 `pending_check` |
| `build198_test.dart`：`a changed local file is never released, and says why` | 原因包含“优化存储空间” | 包含“本地文件与云端备份不一致（本地较小）” |
| `build198_test.dart`：`nothing is ticked at first; the button follows` | 3 个 `PlatformTag`，原因包含“优化存储空间” | 3 个 `PlatformIcon`，没有 `PlatformTag`，原因包含“本地较小” |
| `build197_test.dart`：`preview: author and platform stand in for a title`，改名为 `preview: author stands in for a title` | “小林 · 小红书” | “小林” |

其余断言不变。
