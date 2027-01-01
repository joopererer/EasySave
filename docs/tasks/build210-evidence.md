# 210 验证记录

依据 209 的真机日志 `v16dl_build209.log`。parser 不变，不改界面。

## 重复排队

### 连续两行入队不是重复

同一次保存确认分两组送入队列，两组文件不重叠，合计都是 10 个：

| 日志行 | 云端已有记录，只做确认 | 新文件，需要上传 |
| --- | --- | --- |
| 890、891 | 5 | 5 |
| 2976、2984 | 7 | 3 |
| 7774、7779 | 8 | 2 |

第一组只向 Drive 确认文件还在，三次都是 `gone=0`，没有上传。两组用了同一种日志，因此看起来像重复入队。

### 真正的重复来自 Drive 增量核对

`510cb30b` 的 3 次 `verifying->done` 是 3 轮“删除后重新下载”各上传一次，属于正常。2 次 `uploading->done reason=existing` 是多余的排队：

1. 删除任务把旧文件移入回收站，重新下载后上传了新文件。两个文件的资源 ID 相同，Drive 文件 ID 不同。
2. 增量核对收到旧文件的变动 `trashed=y`，按资源 ID 找到新文件的任务，误判为云端缺失（1112、4104 行）。
3. 新文件自己的变动 `trashed=n`（1121、4110 行）没有撤销前一个判断，任务从“已完成”回到排队（1122、4117 行）。
4. 再次上传前发现云端已有相同文件，以 `existing` 结束。没有重复上传内容，也没有多出文件。

第二轮的 `ed3d7f20`、`eb1dc3ad` 同样如此，共 4 次。

### 修复

- 同一个 Drive 文件的多条变动（含跨页）只取最后状态。
- 旧文件的变动不再影响新文件：本次变动里有新文件自己的状态，或该资源有删除任务记录时，忽略旧文件的变动，日志写 `action=other_copy`。新文件自己被移入回收站时仍会补传。
- 只做确认的一组改用日志 `resave_known`，不再写成 `enqueue`。

### 测试

- `DriveChangesReplacedCopyTest`：旧文件进回收站不影响新文件（同页、顺序颠倒、跨页、只有旧文件的变动）；新文件自己进回收站时补传一次；先移入再恢复、先存在再移入、重复变动。
- `ResaveDuringDeleteTest`：同一文件分两组入队、重复入队、完成后再次入队，都只上传一次。

## `image_filter=1` 的来源（只报告，未修改）

来自 Flutter 内置的 `StretchEffect`，是 Android 上滚动到头时的拉伸效果。App 代码和第三方包都没有使用 `ImageFiltered`。

- Material 3 在 Android 上给可滚动列表套上 `StretchingOverscrollIndicator`，其中的 `ImageFiltered` 一直存在于组件树。
- 只有拉伸量不为 0 时 `enabled` 才为真，才会产生滤镜图层；平时不增加绘制开销。
- 现在的统计只数组件，没有看 `enabled`，因此不准确：有可滚动列表时通常至少为 1，不能说明当时有滤镜在绘制。那次记录没有保存 `enabled`，无法确定当时是否正在拉伸；同一条记录是 `scrolling=false`。
- 如果以后要用这个数，应只统计 `enabled` 为真的组件。

211 已按此修改。

## 真机复测（2026-12-26，James）

日志 `v16dl_build210.log`，3739 行。

- **删除后马上重新下载**：`resave_known files=8`，另有 2 个文件重新上传，`copy_check files=8 ok=8`。旧文件的变动记为 `action=other_copy`（`510cb30b`、`ed3d7f20`），这两个文件没有 `done->queued`。
- **反向测试**：James 在 Drive 网页把 `1f59d1ee`、`0acb3c4c` 移入回收站。立即检查后记为 `action=missing`，`missing=2 requeued=2`；两个文件都重新上传，`md5_match=y`。整份日志没有 `reason=existing`。
