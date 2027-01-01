# Changelog / 更新日志

本文按 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 整理面向用户的主要变化，中英文逐条对应。
This file documents notable user-facing changes following [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), with matching Chinese and English entries.

## [Unreleased]

## [1.20.0] - 2027-01-01

### 新增 / Added

- 收藏：在看图页或帖子卡片上点星标。自动释放提醒不会包含已收藏的帖子。
  Favourites: tap the star in the viewer or on a post card. Free-up reminders leave out favourite posts.
- 「已保存」新增标签视图，每个标签显示封面。
  Saved has a new tag view that shows covers for each tag.
- 可以用原帖链接或帖子 ID 搜索保存过的帖子，也能找到已删除的记录。
  Search saved posts by their original link or post ID, including deleted records.
- 悬浮球和分享入口的「选择下载」可以选用全部标签。长按悬浮球菜单的「全部下载」，可以先选标签再下载。
  The selection panel of the floating bubble and the share entry offers every tag. Long-press "Download all" in the bubble menu to choose tags first.
- 「我的」页重新分组，并支持搜索设置项。
  The settings page is regrouped and can be searched.

### 改进与修复 / Changed and Fixed

- 更新后会在后台核对以前的备份，核对完成前这些文件暂时不能释放。核对后，内容一致的可以照常释放；不一致的会标记原因，本地和云端的文件都保留。
  Earlier backups are checked in the background after the update, and these files cannot be released until then. Matching files can be released as usual; files that differ are marked with the reason, and both copies are kept.
- 如果相册的「优化存储空间」之类的功能把文件换成了压缩版，这些文件会标为「与云端不一致」，不会被释放，云端的原文件保留。
  If a gallery feature such as "Optimize storage" replaced files with compressed versions, they are marked as different from the cloud and are not released. The originals in the cloud are kept.
- 删除帖子和云端备份后又重新保存时，会重新备份，不会因为之前的删除任务而丢失云端文件。
  Posts saved again after they and their cloud backup were deleted are backed up again, and the earlier deletion no longer removes the new cloud files.
- 文件从 Google Drive 回收站恢复后，「云端缺失」会变回「已备份」。
  Files restored from the Google Drive trash change from missing back to backed up.
- 「重试全部失败」只重试真正失败的文件。帖子信息没有变化时不再重复上传。
  "Retry all failed" retries only uploads that really failed. Post information is no longer uploaded again when it has not changed.
- 上传和下载队列统一了界面，显示帖子标题，点击可跳转到帖子。
  The upload and download queues share one design, show post titles and open the post when tapped.
- 内容较多时，「已保存」页滚动更流畅，快速滚动条的误触更少。
  Saved scrolls more smoothly with large libraries, and the fast scrollbar is harder to touch by accident.
- 给旧文件补写来源信息时，每批最多 100 个文件一起授权。
  Adding source information to older files asks for permission once for up to 100 files.
- 断网时会提示「网络不可用」并可重试，不再误提示登录。
  Without a connection, EasySave says so and offers a retry instead of asking you to sign in.
- 修复勾选「显示已删除」后误报「新内容」，以及列表布局进出多选时跳动的问题。
  Fixed a false "new content" notice after showing deleted posts, and the list layout jumping when entering or leaving multi-select.

## [1.19.1] - 2026-12-25

### 修复 / Fixed

- 修复用悬浮球下载后，打开帖子可能提示“未找到可查看的媒体文件”的问题。下载的文件一直都在相册中，只是帖子丢失了与它们的关联。
  Fixed posts downloaded with the floating bubble that could later open with "no viewable media files found". The files were still in the gallery; the post had only lost its link to them.
- 更新后首次启动时，会自动为受影响的帖子重新关联相册中的文件。只关联能确认属于该帖子的文件，不新建、不删除任何媒体。
  On the first start after the update, affected posts are linked to their gallery files again. Only files that verifiably belong to the post are linked, and no media is created or deleted.
- 修复下载已完成，下载队列仍显示最后一项“排队中”的问题。
  Fixed the download queue showing the last item as queued after the download had finished.

## [1.19.0] - 2026-12-24

### 新增 / Added

- 自动释放提醒：在后台查找已完整备份到 Google Drive 的内容并提醒。默认关闭，只提醒，不会自动删除；释放前由你勾选，并经系统确认。
  Free-up reminders find content fully backed up to Google Drive in the background and notify you. They are off by default and never delete anything: you choose what to release, and Android asks for confirmation.
- 「最近一次自动释放」显示上次释放的结果，可一键从 Google Drive 恢复。
  See what was released last time and restore it from Google Drive in one tap.
- 下载前预览视频可边下边播、拖动进度，悬浮窗中也能播放。使用移动数据时会先询问。
  Video previews play while they load and support seeking, also in the floating window. EasySave asks before using mobile data.
- 「存储占用明细」显示各类内容占用的空间，可单独清理缓存。
  Storage usage shows how much space each kind of content takes and lets you clear caches one by one.
- 支持小红书海外版短链接 `r.rednote.com`。
  Support `r.rednote.com` short links from the international version of Xiaohongshu.

### 改进与修复 / Changed and Fixed

- 恢复 X 帖子的解析。帖子已删除、作者账号被暂停等情况会给出明确提示。
  X posts can be parsed again, with clear messages for deleted posts and suspended accounts.
- Google Drive 上已有的原文件不会被覆盖。本地文件与云端不同时，会标记「与云端不一致」并说明原因。
  Original files already in Google Drive are never overwritten. Local files that differ are marked with the reason.
- 释放空间前核对本地和云端文件，不一致时自动跳过并保留本地文件。从云端找回备份记录时也会核对文件内容。
  Local files are checked against their cloud copies before freeing space and are kept if they differ. File contents are also checked when backup records are recovered from the cloud.
- 内容较多时，「已保存」页的滚动、拖动滚动条和切换视图更顺畅。加载失败的封面不再反复下载。
  Scrolling, dragging the scrollbar and switching views in Saved are smoother with large libraries. Covers that fail to load are no longer downloaded repeatedly.
- 连上 Wi-Fi 后，等待中的上传会自动开始，App 在后台时也有效。修复上传角标残留数字或反复闪烁的问题。
  Waiting uploads start automatically once Wi-Fi is back, even in the background. The upload badge no longer flickers or keeps an outdated count.
- 修复未完成的下载可能不显示在队列中的问题。上传队列中「云端缺失」的内容可以移除或重新备份。
  Fixed unfinished downloads that could be missing from the queue. Items missing from the cloud can be removed from the upload queue or backed up again.
- 修复查看器中封面加载和长按缩略图的问题，双指缩放时不再误翻页。
  Fixed cover loading and thumbnail long-press in the viewer. Pinch-to-zoom no longer turns the page by accident.

## [1.18.0] - 2026-12-20

### 新增 / Added

- 在「已保存」中直接播放仅在 Google Drive 的视频。长按实况照片可静音播放，松手停止。
  Stream videos stored only in Google Drive from Saved. Press and hold a Live Photo to play it silently, then release to stop.
- 播放缓存最多占用 128 MiB，可查看用量并清除。使用移动数据时每次播放前都会询问，已完整缓存的内容免确认。
  View and clear up to 128 MiB of playback cache. EasySave asks before each playback on mobile data unless the entire file is cached.

### 改进与修复 / Changed and Fixed

- 本机和云端视频共用控制条，显示当前时间和总时长，可拖动进度。释放本机空间后，视频卡片仍可显示时长。
  Local and cloud videos share playback controls with elapsed time, total duration and seeking. Video cards can still show duration after you free up device space.
- 切到后台自动暂停，前台播放和加载不再因内存信号中断。播放意外中断时会提示重试。
  Playback pauses in the background. Memory notifications no longer interrupt foreground playback or loading. Unexpected interruptions show a retry message.
- 修复删除帖子后立即重新下载时，记录可能未回到「已保存」的问题。
  Fixed an issue where a post downloaded again immediately after deletion could be missing from Saved.

## [1.17.0] - 2026-12-18

### 新增 / Added

- 「已保存」可搜索标题、作者、正文、话题和文件名，结果高亮关键词，摘要显示命中上下文。
  Search Saved by title, author, caption, topic or filename. Results highlight matches and show the surrounding text.
- 下载时可选帖子标签，原生面板也能选已有标签。支持批量编辑和管理标签，标签可同步到 Google Drive，恢复前可查看带标签的帖子数。
  Choose tags when downloading, including existing tags in the native panel. Manage tags, edit them in bulk, sync them to Google Drive and preview the tagged post count before restoring.

### 改进与修复 / Changed and Fixed

- 统一操作配色，修复悬浮球任务结束时的进度显示。重新下载本机已有内容前会先确认。
  Actions use consistent colors. The floating button now shows final progress correctly. EasySave asks before downloading local items again.
- 实况照片的图片和视频成对恢复，释放空间时加强整组检查。查看云端图片不再向来源平台请求视频。
  Restore both parts of a Live Photo together and check the pair before freeing space. Viewing cloud photos no longer requests videos from the source platform.
- 改进高清预览缓存和占位图比例，隐藏诊断日志中的链接、路径和帖子标识。
  Improved HD preview caching and placeholder sizing. Diagnostic logs redact links, paths and post IDs.

## [1.16.1] - 2026-12-12

### 新增 / Added

- **多选操作栏新方案（默认网格面板）**：所有操作按固定位置排列在 2×4 网格中，不适用的操作置灰而非隐藏，每个操作使用固定颜色便于识别，并显示适用的帖子数；进入或退出多选时列表不再跳动。
- **开发者选项新增「多选操作栏方案」**：可在 A（固定图标栏）/ B（自适应图标栏）/ C（网格面板，默认）/ D（竖向列表面板）和现行（对照）之间实时切换对比（实验功能）。
- **队列图标配色**：已保存页和云备份页的上传、下载队列图标使用与对应操作一致的颜色。

### 改进 / Changed

- **New multi-select action bar scheme (default: grid panel)**: All actions are laid out in a fixed 2×4 grid; inapplicable actions are greyed out instead of hidden; each action uses a fixed colour for quick recognition and shows the applicable post count; the list no longer jumps when entering or leaving multi-select.
- **Developer option "Multi-select bar scheme"**: Switch live between A (fixed icon bar) / B (adaptive icon bar) / C (grid panel, default) / D (vertical list panel) and legacy (control) (experimental).
- **Queue icon colours**: Upload and download queue icons on the Saved page and Cloud Backup page now use the same colours as the corresponding actions.

## [1.16.0] - 2026-12-11

### 新增 / Added

- **释放手机空间（已备份媒体本地清理）**：
  - 提供三个入口：已保存页多选操作栏「释放」、大图查看器菜单「释放此文件」、以及「我的 → 云备份 → 释放空间」批量管理页面；
  - 批量释放页面支持后台本地扫描估算（展示「可释放 N 项，共 X GB」与「累计已释放 Y GB」），支持按时间（全部 / 30 天前 / 90 天前 / 180 天前）、平台、类型（全部 / 图片含 Live 图 / 视频）组合筛选，支持按大小或时间排序与全选/取消全选；未连接 Google Drive 时入口置灰提示；
  - 删除前执行严格安全校验：实时向 Google Drive 校验云端备份存在且未移入回收站（`trashed=false`），流式计算本地文件 MD5 与云端 `md5Checksum` 逐一比对；实况照片（Live 图）整组必须全部满足条件才整组释放，任一校验不通过自动跳过并展示原因（发现云端已被删除时立即重新入队备份）；
  - 系统删除按每批最多 200 个文件分批确认，校验阶段支持随时取消；
  - 释放前为每个文件生成本地小缩略图并保存在应用私有目录（不受「清除缓存」影响），离线状态下也可在已保存页和查看器正常浏览，「仅在云端」帖子保留显示并支持随时「下载到本机」；
  - 在大图查看器中打开「仅在云端」图片时，自动（遵守「仅 Wi-Fi」设置，移动网络下可点击「查看原图（X MB）」）从 Drive 加载原图并淡入替换，保持缩放与位置不变，点击「下载到本机」时直接复用已校验的缓存原图，无需重复下载。
- **Free Up Phone Space**:
  - Added three entry points: **Free up** in the Saved page multi-select bar, **Free this file** in the viewer menu, and a dedicated batch management page under **Me → Cloud Backup → Free Up Space**;
  - The batch page scans locally in the background (showing total releasable items/GB and cumulative freed GB), supports combined filters by age (All / >30d / >90d / >180d), platform, and type (All / Images & Live Photos / Videos), sorting by size or time, and Select All / Deselect All; the entry is disabled with a prompt when Google Drive is not connected;
  - Runs strict safety checks before deletion: real-time Drive verification (exists, not trashed) and streaming local MD5 comparison against Drive's `md5Checksum`; Live Photo groups are verified and freed atomically as a whole, and any failed item is skipped with a clear reason (if Drive backup was trashed, local copy is kept and re-queued for backup immediately);
  - System delete confirmation runs in batches of up to 200 URIs, with cancellation supported during verification;
  - Generates a small local thumbnail in app-private storage before freeing (unaffected by **Clear Cache**) so cloud-only posts stay visible offline and can be downloaded back to the gallery anytime;
  - Viewing a cloud-only image in the full-screen viewer loads the original from Drive in the background (respecting **Wi-Fi only**, with a **View original (X MB)** button on mobile data) and cross-fades it in without resetting zoom or pan; tapping **Download to device** reuses the verified cached original directly.

### 改进 / Changed

- **长按直接进入多选与「更多」菜单**：在已保存页（帖子、全部、创作者内帖子列表）长按卡片不再弹出旧菜单，而是直接进入多选模式并选中该帖；原「下载到本机」「重下」「找回」（开启「显示已删除」时）收纳至操作栏最右侧的「更多」（⋮）菜单中。
- **多选操作栏统一**：固定显示「分享、备份、释放、删除」四个主按钮（不适用时置灰禁用），角标统一显示适用的帖子数（仅部分适用时显示），并在仅对部分帖子执行时弹出明确说明（如「将分享 N 个帖子，另外 M 个仅在云端，无法分享。」）。
- **查看器「仅在云端」胶囊与信息行**：仅在云端的文件改用半透明底部胶囊（「仅在云端 · 下载到本机」），在信息行上方靠右对齐，约 2 秒后或交互时自动收起为小云图标（下载中显示进度圈）；信息行提前显示「云端 · 格式 · 大小」，原图加载后补全分辨率；点击「找回」或「下载到本机」立即锁定「下载中…」状态，消除闪烁。
- **Direct Long-Press Multi-Select & "More" Menu**: Long-pressing a card in Saved (Posts, All, or Creator posts) now enters multi-select mode directly and selects that item; **Download to device**, **Re-download**, and **Recover** (when **Show deleted** is enabled) are grouped under a new **More** (⋮) menu on the right.
- **Unified Multi-Select Bar**: Always keeps **Share, Backup, Free up, Delete** visible in fixed positions (greyed out when inapplicable), uses applicable post counts on corner badges (when partial), and displays a clear partial-action confirmation dialog before running.
- **Cloud-Only Viewer Capsule & Info Strip**: Replaced the centered button on cloud-only items with a right-aligned translucent capsule above the info strip that auto-collapses into a small cloud icon after ~2s or on interaction (showing a progress ring while downloading); info strip immediately displays `Cloud · Format · Size` and fills in dimensions once the original loads; eliminated button label flicker after tapping **Download to device** / **Recover**.

### 修复 / Fixed

- 修复飞行模式/离线冷启动后，已释放空间或「仅在云端」帖子的角标被旧下载批次记录覆盖回「已备份」的问题。
- 修复调试取消已释放标记或恢复关联后，部分场景写回错误或失效媒体 ID 导致状态异常的问题。
- 修复「我的」页面版本号在重启后需要等待较长时间才显示的问题（改为立即读取本地版本信息）。
- 修复悬浮球及已保存页在部分恢复/重新入队场景下的进度与状态同步问题。
- Fixed cloud-only / freed posts reverting to a backed-up checkmark after an offline cold restart due to stale download-batch settlement.
- Fixed stale or invalid media IDs being written back in certain recovery/unmark flows.
- Fixed the version number on the **Me** page taking a long time to appear after app restart.
- Fixed floating bubble and Saved page progress/state sync edge cases during restore and re-enqueue flows.

### 已知限制与隐私 / Known Limitations & Privacy

- **系统相册回收站**：小米（MIUI/HyperOS）等部分系统相册会把释放删除的文件暂存在系统「最近删除」中，需在系统相册清空后才能真正腾出存储空间。
- **云端备份删除**：若后续在 Google Drive 中删除了已释放文件的备份，App 内将无法再从 Drive 下载，只能通过原帖链接重新下载。
- **在线查看限制**：视频和实况照片（Live 图）的动态部分目前不支持在线播放，需要点击「下载到本机」后才能播放。
- **缩略图加载性能**：当设备相册文件数量较多时，已保存页缩略图仍可能加载较慢，将在后续版本持续优化。
- **隐私政策 / Privacy Policy**：[https://joopererer.com/easysave/privacy/](https://joopererer.com/easysave/privacy/)

- **System Gallery Trash**: Some Android skins (such as Xiaomi MIUI/HyperOS) move deleted files to the system gallery's **Recently Deleted** album; emptying it there is required to reclaim actual storage.
- **Deleted Drive Backups**: If you later delete freed backups from Google Drive, they can only be re-downloaded from the original post link.
- **Online Playback**: Videos and the motion clip of Live Photos cannot be streamed online in this release and must be downloaded to the device to play.
- **Thumbnail Performance**: On devices with very large galleries, Saved-page thumbnails may still load slowly; further optimization is planned.
- **Privacy Policy**: [https://joopererer.com/easysave/privacy/](https://joopererer.com/easysave/privacy/)

## [1.15.0] - 2026-12-09

### 新增 / Added

- **从 Google Drive 恢复（换机与重装找回）**：
  - 新增「从 Google Drive 恢复」页面与增量目录同步，可对比云端备份与本机记录，查看可恢复的帖子与文件概览，并支持一键恢复或按需恢复到本机相册；
  - 恢复下载统一经由后台传输队列执行，支持断点续传、遵守「仅 Wi-Fi」设置（移动网络下自动等待 Wi-Fi），且队列与恢复页状态实时同步；
  - 云端存储按平台归档（媒体位于 `EasySave/media/<platform>/`，去掉了月份一层目录；缩略图位于 `EasySave/thumbs/<platform>/`；帖子信息位于 `EasySave/posts/`），并兼容既有云端文件的识别与迁移。
- **「仅在云端」筛选与已删除媒体找回**：
  - 「已保存」页新增「仅在云端」筛选，快速定位已备份到 Drive 但尚未在本机相册中的媒体；
  - 新增「显示已删除」开关及恢复流程：本机已删但云端有备份的媒体可直接从 Drive 恢复下载；本地与云端均缺失的文件提供「重新下载」；已删除的帖子支持「从记录中移除」；长按菜单新增「重下」；
  - 在 Google Drive 网页上删除（移到回收站）的文件，App 会识别为云端已删除，不再从回收站恢复。
- **云端缩略图**：
  - 「仅在云端」与本机缺失的记录支持加载并缓存 Google Drive 云端缩略图（视频同步提取封面帧），失败项带冷却缓存避免重复请求。
- **高清预览与保存复用**：
  - 解析预览页点开大图时先显示低清占位，同时按保存流程相同的画质策略、请求头与按域名匹配的 Cookie 在后台异步加载高清图，完成后约 200ms 淡入替换（保持当前缩放与平移位置）；仅加载当前页并最多预取相邻一页，滑走自动取消，右下角显示实际图片分辨率；
  - 悬浮球长按预览同样先显示缩略图，再加载高清图；
  - 高清预览缓存（`preview_hd`，约 300MB LRU、24 小时过期、无全局索引的并发安全设计）在主界面与悬浮球「选择下载」间共享；
  - 保存时若命中完整且校验通过的高清缓存，直接通过原生传输引擎复用本地文件落盘，写入一致的 XMP 来源信息、触发 Drive 自动备份并同步更新悬浮球、通知与下载队列进度。
- **分享「选择下载」入口**：
  - 系统分享面板新增「EasySave：选择下载」入口（无需悬浮窗权限即可选图下载），原「EasySave 后台下载」更名为「EasySave：全部下载」。

- **Restore from Google Drive**:
  - Added incremental Drive catalog sync and a dedicated **Restore from Google Drive** flow to inspect recoverable posts/files and restore media back to the device gallery on demand or in batch;
  - Cloud restores run through the unified background transfer queue with byte-range resume, respect the **Wi-Fi only** setting (waiting for Wi-Fi on mobile data), and keep queue and restore states in sync;
  - Drive storage is organized by platform (`EasySave/media/<platform>/` without the month subfolder, thumbnails in `EasySave/thumbs/<platform>/`, and post metadata in `EasySave/posts/`) with backward compatibility for existing cloud files.
- **Cloud-Only Filter & Deleted Media Recovery**:
  - Added a **Cloud-only** filter on the Saved page to surface items backed up to Drive that are not currently on the device;
  - Added a **Show deleted** toggle and recovery flow: items deleted locally but backed up to Drive restore directly from Drive; items missing both locally and in the cloud offer **Re-download**; deleted posts can be **Removed from records**; long-press menu adds **Re-download**;
  - Files trashed on Google Drive web are now recognized as deleted in the cloud and will not be restored from Trash.
- **Cloud Thumbnails**:
  - Cloud-only and locally missing items now load and cache Drive thumbnails (including video cover frames), with failure-cooldown caching to avoid redundant requests.
- **HD Image Preview & Save Reuse**:
  - Opening a full-screen preview image now displays the low-res placeholder immediately while asynchronously fetching the exact save-selected HD candidate (with matching headers and per-domain cookies) and cross-fading (~200ms) without resetting zoom or pan; prefetches at most one adjacent page, cancels off-screen requests, and displays actual image dimensions;
  - Floating bubble long-press preview also displays the thumbnail first before loading the HD image;
  - The HD preview cache (`preview_hd`, ~300MB LRU, 24h TTL, lock-free per-entry files) is shared between the main app and the floating bubble's **Choose to Download** flow;
  - When saving, verified HD cache hits are reused directly via the native transfer engine, preserving XMP provenance embedding, Drive auto-backup triggers, and floating bubble / notification / queue progress updates.
- **Share "Choose to Download" Entry**:
  - Added **EasySave: Choose to Download** to the system share sheet (no overlay permission required), and renamed the existing **EasySave 后台下载** entry to **EasySave: Download All** (`EasySave：全部下载`).

### 改进 / Changed

- **云端删除改为移入回收站（更安全）**：删除帖子时勾选「同时删除云端」，现在会将 Google Drive 中的媒体文件、缩略图和帖子信息移入回收站（30 天内可在 Drive 中找回），不再像 v1.14 那样直接永久删除。
- **传输队列交互完善**：下载队列新增「清空已完成」与删除失败项操作；上传队列显示每条任务的添加或完成时间。
- **快速滚动条优化**：扩大抓取热区并配置 Android 10+ 右侧系统返回手势排除区；拖动时把手 1:1 跟随手指移动（含放大状态下的轨道与把手尺寸重算）；松手后立即隐藏月份标签，约 1.5 秒后恢复细条并淡出（惯性滚动结束时重置计时）。
- **已保存页性能与交互改进**：
  - 优化离线与冷启动流程，启动阶段延后非首屏重型相册扫描与全量解码，首屏更早可交互；
  - 快速拖动滚动条时暂停无谓解码并显示占位框；新增「回到顶部」缩略图优先队列，快速回顶后优先补齐顶部可见缩略图；
  - 工具栏改为紧凑图标菜单，移除高风险的「清空历史记录」入口；统一「已保存」导航文案并提升 AI 徽标对比度。

- **Safer Cloud Deletion (Move to Trash)**: When deleting a post with **Also delete from cloud** checked, media files, thumbnails, and post metadata are now moved to the Google Drive Trash (recoverable in Drive within 30 days) instead of being permanently deleted as in v1.14.
- **Transfer Queue Improvements**: Download queue now supports **Clear completed** and deleting failed items; upload queue shows the added or completed timestamp for each item.
- **Fast Scrollbar**: Enlarged the drag hit target with Android 10+ right-edge gesture exclusion; thumb now tracks finger movement 1:1 (accounting for expanded thumb/track dimensions); month bubble hides immediately on release and the thumb collapses and fades out ~1.5s after drag or inertial scroll settles.
- **Saved Page Performance & UX**:
  - Faster offline/cold startup by deferring heavy album scans and non-viewport work;
  - Suppresses wasteful thumbnail decoding while dragging (showing clean placeholders) and prioritizes top visible thumbnails via a scroll-to-top priority queue;
  - Compact icon menus on the toolbar, removed the risky "Clear all history" menu action, unified "Saved" wording, and improved AI badge contrast.

### 修复 / Fixed

- 修复飞行模式下打开 App 崩溃的问题。
- 修复悬浮球外圈进度与数字计数不同步的问题。
- 修复已删除帖子的链接在复制后仍提示下载的问题。
- 修复刚下载的视频或已存在相册的文件偶发误判「不在本机」的问题（`_unreadableIds` 增加过期时间与原生复核，并立即结算既有相册关联）。
- 修复创作者模式 2×2 四宫格封面在部分尺寸下的渲染异常。
- 修复部分场景下 Live 图配对/角标显示不一致，以及从帖子重新下载未正确经由解析预览的问题。
- 统一剪贴板链接去重规则与跨引擎传输通道的后台线程调度，降低主线程卡顿与状态不同步风险。

- Fixed a crash when opening the app in airplane mode.
- Fixed the floating bubble's outer progress ring falling out of sync with the numeric count.
- Fixed deleted post links still triggering a download prompt when copied to the clipboard.
- Fixed false "Not on device" status on newly downloaded or pre-existing gallery videos (added TTL and native re-check to `_unreadableIds`, plus immediate existing-album settlement).
- Fixed creator-mode 2×2 collage thumbnail layout/rendering issues.
- Fixed Live Photo pairing/badge inconsistencies and routed post re-downloads properly through parse & preview.
- Unified clipboard link deduplication and moved transfer channel dispatching off the main thread to reduce jank.

### 已知限制与隐私 / Known Limitations & Privacy

- 相册文件较多时，已保存页缩略图仍可能加载较慢，将在后续版本持续优化。
- 「释放手机空间」功能将在 **v1.16** 提供。
- **隐私政策**：[https://joopererer.com/easysave/privacy/](https://joopererer.com/easysave/privacy/)
- **Known Limitations & Privacy**:
  - When the device gallery contains a large number of files, thumbnails on the Saved page may still load slowly; further optimization is planned for upcoming releases.
  - "Free up phone space" will arrive in **v1.16**.
  - Privacy Policy: [https://joopererer.com/easysave/privacy/](https://joopererer.com/easysave/privacy/)

## [1.14.0] - 2026-12-02

### 新增 / Added

- **Google Drive 云备份（阶段 1）**：
  - **账号连接与最小权限**：支持在「我的 → 云备份」登录并授权 Google Drive；仅申请应用创建文件权限（`drive.file`），EasySave 只能访问自己创建的目录与文件，无法查看或修改你网盘中的其他任何内容；支持随时「仅断开」或「断开并撤销授权」，授权失效时明确提示「需要重新授权」。
  - **可控备份策略**：「自动备份」默认关闭（需手动开启），开启后 App 内与悬浮球下载完成自动进入备份队列；提供「仅在 Wi-Fi 下备份」开关（默认开启），使用移动网络时暂停等待 Wi-Fi 后自动继续；Drive 空间不足时自动暂停并提示清理后重试。
  - **上传队列与断点续传**：复用统一后台传输服务与 Google Drive 可续传上传协议，支持查看每项进度、暂停/继续、重试、取消与「清除已完成」（清除队列展示后仍保留历史页云备份角标）；断网或杀进程重开后从服务器已接收偏移继续上传。
  - **备份状态角标**：历史瀑布流、列表与大图浏览页展示云备份状态（排队、上传中、已备份、等待网络/Wi-Fi、失败、云端缺失），并在「开发者选项」提供 A / B / C 三套角标样式实时切换。
  - **双向对账与云端补传**：自动与手动对账会检查 Google Drive 中文件是否仍在且完整，若在 Drive 网页端被删除，本地会标为「云端缺失」，支持自动补传或手动一键重新备份。
  - **帖子信息 JSON 与删除联动**：每个帖子全部媒体备份完成后，在 Drive 同步写入 `posts/<platform>_<postId>.json` 元数据（单张删除时自动重写）；在历史页删除帖子时，可按需勾选「同时删除 Google Drive 上的备份」。
  - **Added Google Drive Cloud Backup (Phase 1)**:
    - **Account & least-privilege scope**: Connect your Google account under **Mine → Cloud Backup** using the `drive.file` scope only—EasySave can only access files it created and cannot see or modify anything else in your Drive; supports disconnecting or revoking access, with clear re-authorization prompts when access expires.
    - **Backup controls**: Auto-backup is **off by default**; when enabled, downloads from both the app and the floating bubble enqueue automatically. Includes a **Wi-Fi only** toggle (on by default) and pauses automatically when Drive quota is exceeded.
    - **Upload queue & resumable uploads**: Built on the unified background transfer service and Drive's resumable upload protocol, with per-item progress, pause/resume, retry, cancel, and "Clear completed" (which keeps history backup badges intact); resumes from the server's last received byte offset across disconnects and process kills.
    - **Backup badges**: Shows backup status across history waterfall cards, list rows, and the fullscreen viewer (with three switchable A / B / C badge styles in Developer Options).
    - **Reconciliation & re-backup**: Reconciles against Drive so files deleted on Drive web are marked "Missing on cloud" and can be re-backed up automatically or manually.
    - **Post metadata JSON & cloud delete option**: Writes `posts/<platform>_<postId>.json` once a post's media finishes uploading (and updates it on single-item deletion); deleting a post in history offers an optional "Also delete backup on Google Drive" checkbox.

### 改进 / Changed

- **统一传输与备份通知合并**：下载与云备份共享同一条前台通知，同时展示下载与备份进度、等待网络/Wi-Fi 状态，并在两项任务都空闲时防闪烁展示合并完成摘要，点击通知可直达对应队列。
- **剪贴板自动识别去重**：已在历史记录中、正在队列下载中或同一内容此前已提示过的链接，回到 App 或重启 App 后不再重复弹窗打扰。
- **数量角标统一样式**：列表模式缩略图的多图数量角标移至右上角，采用固定高度（18dp）、最小宽度与等宽数字，与瀑布流卡片数量标签统一规格，避免在 76dp 缩略图下与「视频」标签或右下角云角标重叠。
- **区分本地与云端入口**：「我的」页原「备份与恢复」改名为「本地备份与恢复」并更换图标，与「云备份」清晰区分。
- **Improved**:
  - **Unified transfer notification**: Merges download and Drive backup progress, waiting-network/Wi-Fi states, and debounced completion summaries into one foreground notification with deep links to the corresponding queue.
  - **Clipboard prompt deduplication**: Suppresses repeated clipboard prompts for links already in history, actively downloading in queue, or previously prompted (persisted across app restarts).
  - **Unified count badge geometry**: Moves list-row multi-item count badges to the top-right with fixed 18dp height, minimum circular width, and tabular figures matching waterfall cards, preventing overlap with type pills and cloud badges.
  - **Local backup clarity**: Renamed "Backup & Restore" to "Local Backup & Restore" with a distinct icon under Mine.

### 修复 / Fixed

- 修复悬浮球后台下载触发自动备份后，主界面历史卡片云备份角标未及时更新或从「未备份」直接跳变「已备份」的问题。
- 修复后台服务空闲停止或重启、以及引擎连接失效后事件通道订阅静默中断导致传输与备份状态停止刷新的问题（自动退避重连并在重连与切回前台时拉取快照补齐）。
- 修复上传队列执行「清除已完成」后历史卡片角标丢失、以及部分历史记录与云端任务匹配键不一致的问题。
- 修复单条实况图或边车文件在部分场景下配对、重传及从 Drive 恢复匹配异常的问题。
- 修复 TikTok 图文帖下载时误判需要 Cookie 导致的「cookie missing」重解析死循环问题；并为链接重解析增加次数上限（最多 2 次）与明确失败原因提示（需要登录 / 链接失效 / 网络问题）。
- 将历史页与大图页「上传中 / 校验中」云备份角标进度环改为持续旋转的不确定进度弧（覆盖 A/B/C 三套角标，支持离开屏幕停止与系统「减少动画」设置）。
- 优化历史页创作者筛选栏布局，将筛选标签移至分段按钮下方独立行（「创作者：<名称> · N 个帖子 ✕」，长名称省略号截断），避免与顶部按钮挤压。
- **Fixed**:
  - Fixed backup badges failing to update or jumping straight from none to done after floating-bubble downloads.
  - Fixed event-bridge subscriptions silently dropping across service restarts or dead sinks (now drops dead sinks, resubscribes with backoff, and backfills state snapshots on resume).
  - Fixed "Clear completed" erasing history backup badges and unified asset-id badge keys across platforms.
  - Fixed Live Photo / sidecar pairing and Drive-to-local restoration matching edge cases.
  - Fixed TikTok photo posts wrongly requiring cookies and looping in reresolve, and capped transfer reresolves at 2 attempts with explicit login/expired/network failure reasons.
  - Switched "uploading / verifying" cloud-backup badge rings across all A/B/C styles to an indeterminate spinning arc that pauses off-screen and respects system reduce-motion settings.
  - Moved active creator/platform filter tags into a dedicated full-width bar below the view switcher with ellipsis truncation for long creator names.

### 已知限制与隐私 / Known Limitations & Privacy

- **后续版本规划**：「从 Google Drive 恢复」（换机恢复）与「仅在云端 / 释放手机空间」将在后续版本（阶段 2、阶段 3）提供。
- **沿用已知问题**：极少数视频下载完成后立即打开可能提示「不在本机」，但系统相册可正常播放，重启 App 后恢复正常；计划在后续版本修复。
- **隐私政策**：[https://joopererer.com/easysave/privacy/](https://joopererer.com/easysave/privacy/)
- **Known Limitations & Privacy**:
  - "Restore from Google Drive" and "Free up phone space (cloud-only)" will arrive in upcoming releases (Phases 2 & 3).
  - Existing known issue: in rare cases, opening a video immediately after download finishes may show "Not on device" while playing normally in the system gallery (restarting the app resolves it); planned for a follow-up fix.
  - Privacy Policy: [https://joopererer.com/easysave/privacy/](https://joopererer.com/easysave/privacy/)

## [1.13.0] - 2026-11-27

### 重要提示 / Important Notice

- **包名变更为 `com.joopererer.easysave`**：新版会作为新 App 安装，**不能覆盖旧版**（`com.james.easysave`）；旧版数据请用**本地备份导出**、在新版中**导入**；**导出前请先让下载完成或取消**；**确认无误后再卸载旧版**（平台账号登录态与未完成下载任务不随备份迁移，需在新版重新登录）。
- **Package ID changed to `com.joopererer.easysave`**: This release installs as a separate app and **will not overwrite the previous version** (`com.james.easysave`). Export your history and settings from the old app via **Local Backup**, import the backup file in the new app (**finish or cancel active downloads before exporting**), and **uninstall the old app only after verifying everything is restored** (platform login sessions and in-progress downloads do not transfer).

### 客户端 / App

- 统一后台传输服务（阶段 0）：
  - 新建基于 OkHttp 的原生后台传输服务，统一驱动主界面与悬浮球下载，支持断点续传、断网自动等待恢复与存储空间不足提示；
  - 默认开启新下载链路，并在「开发者选项」保留「使用旧下载链路（回退用）」开关（默认关闭）；
  - 原生端完成来源信息（XMP）写入、C2PA 边车成对写入、实况图（Live Photo）成对入库及相册保存，主界面、悬浮球与系统通知进度实时同步。
  Unified background transfer service (Phase 0):
  - Introduced a native OkHttp-backed background transfer service unifying main UI and floating bubble downloads, with byte-range resume, automatic network wait/recovery, and insufficient-storage prompts;
  - Enabled the new transfer pipeline by default, keeping a "Use legacy download pipeline (fallback)" toggle (default off) under Developer Options;
  - Natively handles XMP provenance embedding, paired C2PA sidecar writes, atomic Live Photo pair publishing, and MediaStore gallery import, keeping the main UI, floating bubble, and notifications in sync.

- 历史页体验与跨引擎查看优化：
  - 历史页「回到顶部」按钮与「有 N 条新内容 ↑」提示改为在第一行帖子不再完全可见时即平滑淡入（含防闪烁滞回），回到顶部后隐藏，各视图模式保持一致；
  - 在顶部且未滚动时收到新帖子会自动平滑滚回顶部展示最新内容；
  - 在浏览界面删除帖子最后一项时同步删除该帖子记录，避免返回历史页后残留空帖子；
  - 修复新传输链路写入相册的视频元数据与发布后媒体扫描，确保立即在 App 内与系统相册中正常播放。
  History page & cross-engine viewing improvements:
  - Updated the "Back to top" button and "N new items ↑" banner to fade in as soon as the first row is no longer fully visible (with anti-flicker hysteresis) across all view modes, and hide upon returning to the top;
  - Automatically scrolls smoothly to the top when a new post arrives while already at the top and not scrolling;
  - Removes the post record when its last remaining item is deleted from the viewer;
  - Fixed video MediaStore metadata and post-publish media scanning in the new transfer pipeline so newly saved videos play immediately in both the app viewer and system gallery.

### 已知问题 / Known Issues

- 个别视频下载完成后立即打开，可能显示「不在本机」，但系统相册可正常播放；重启 App 后恢复正常。将在 v1.13.1 修复。
  In rare cases, opening a video immediately after download finishes may show "Not on device" even though it plays normally in the system gallery; restarting the app resolves this. Planned to be fixed in v1.13.1.

## [1.12.1] - 2026-11-22

### 客户端 / App

- 历史页新增「返回顶部」按钮：
  - 列表向下滚动超过约两屏时，右下角优雅淡入返回顶部按钮，回到顶部附近时自动隐藏；
  - 点击按钮平滑回滚至顶部；长距离浏览时自动采用快速跳跃并平滑过渡，保证 500ms 内快速归位。
  Scroll-to-top button in history:
  - A scroll-to-top button smoothly fades in at the bottom-right after scrolling down about two screens and fades out near the top;
  - Tapping smoothly scrolls back to the top, utilizing a quick jump transition for long scroll distances within 500ms.

- 历史页「新内容提示」与新增卡片高亮：
  - 正在浏览历史时，若后台有新帖子下载完成，不会打乱当前阅读位置，顶部会提示「有 N 条新内容 ↑」，点一下即可平滑回到顶部；
  - 手动滑回顶部时提示条也会自动消失；新出现的内容卡片带有短暂的微光高亮反馈。
  New content indicator and card highlight in history:
  - While browsing down the history list, newly completed background downloads show a floating "N new items ↑" chip at the top without disrupting scroll positions;
  - Tapping the chip or scrolling back to the top dismisses the indicator and highlights new cards with a subtle temporary border accent.

- 修复实况图标记：
  - 修复了部分从备份或相册扫描恢复的实况帖子在历史页缺少 Live 标记的问题；
  - 启动时自动检查并修复存量记录中缺失的实况标记，无需重新导入。
  Live photo badge alignment and repair:
  - Resolves missing Live badges on posts imported from backups or gallery rebuild scans;
  - Automatically heals missing Live badges in legacy records on app launch without requiring re-imports.

- 下载状态提示在各处统一：
  - 统一了历史卡片、下载队列、解析保存弹窗、悬浮球与系统通知上的状态文案与图标；
  - 例如在存储空间不足时，预览页底部的保存弹窗也会如实显示「空间不足」（不再显示「已暂停」）。
  Unified download status presentation:
  - Unified status text and icons across history cards, download queue, parsing save dialogs, floating bubble, and system notifications;
  - Consistently displays "Insufficient storage" across all surfaces (including the save dialog) when disk space is low.

## [1.12.0] - 2026-11-21

### 客户端 / App

- 大文件断点续传：
  - 支持手动暂停与继续，继续下载时从已有进度恢复；
  - 下载中断网后会在网络恢复时自动续传，网络在 Wi-Fi 与移动网络之间切换时不中断；
  - 保护已下载数据，网络异常与重试耗尽时安全挂起并提示继续，不会轻易从头重下。
  Resumable downloads for large files:
  - Supports pause and resume, resuming seamlessly from downloaded progress;
  - Automatically resumes when network reconnects after disconnection; network switches between Wi-Fi and mobile data no longer interrupt in-flight downloads;
  - Preserves downloaded data safely on network errors or retry exhaustion with a prompt to continue, preventing accidental restart from scratch.

- 悬浮球下载进度同步：使用悬浮球在后台下载时，主程序内的历史记录与下载队列中也能实时看到下载进度。
  Bubble download progress sync: when downloading via the floating bubble, progress is now synced in real time to the main app's history and download queue.

- 下载卡片交互与状态展示优化：
  - 点击卡片封面与主体可直接打开大图预览，点击底栏左侧进入下载队列；
  - 优化底栏暂停/继续按钮，触控区域更大且响应更灵敏；
  - 下载完成后进入保存阶段明确显示「正在保存到相册」，不再停滞在 100%；
  - 存储空间不足时，卡片与队列明确提示需要多少空间并提供清理后继续操作。
  Download card interaction and status display improvements:
  - Tapping the card cover or body directly opens fullscreen preview; tapping the left bottom bar navigates to the download queue;
  - Enhanced pause/resume button with a larger touch target and instant responsive feedback;
  - Shows clear saving phase status ("正在保存到相册") after download reaches 100%, removing the perceived freeze;
  - Clearly displays required and available storage when disk space is insufficient, with an action to continue after cleanup.

- 批量删除与删除计数体验优化：
  - 全屏大图浏览中多选批量删除整合为单次 App 确认与单次系统相册授权；
  - 删除确认弹窗中，实况照片会如实显示包含的实际文件数（静态图加视频）。
  Batch deletion and item count improvements:
  - Batch deletion in fullscreen viewer now requires only a single app confirmation and a single gallery permission request;
  - Deletion confirmation dialog accurately shows the actual number of files included for Live photos (image plus video).

- 缩略图与全屏浏览优化：
  - 历史页缩略图加载超时后先显示网络封面，原清晰缩略图就绪后会自动平滑变清晰；
  - 全屏大图浏览底部新增半透明信息条，展示分辨率、格式、大小及视频时长，数秒后自动收起为图标，点击可展开完整详情面板。
  Thumbnail and fullscreen viewer enhancements:
  - History cards fall back to low-res covers on thumbnail timeout, smoothly fading in sharp thumbnails once ready;
  - Adds a translucent media info strip at the bottom of fullscreen viewer showing dimensions, format, size, and duration, collapsing into an icon and expandable to full metadata details.

- 站点解析与体验优化：
  - 小红书域名切换收敛，登录状态判定更精准，未登录或跳转时提供明确的登录引导，不再展示原始代码报错；
  - TikTok 地区受限时给出明确的平台限制提示并保留打开原链接；
  - 悬浮球后台引擎启动逻辑精简，冷启动速度显著提升。
  Site parsing and experience improvements:
  - Bounded Xiaohongshu domain switching with more accurate login detection and clear sign-in prompts instead of raw exceptions;
  - Improved TikTok region restriction notice with an option to open original link;
  - Streamlined floating bubble background engine startup for much faster cold starts.

- 已知限制：
  - 极端不稳定的网络环境下，自动续传重试耗尽后可能需要手动点击「继续」；
  - 超大视频文件下载完成后，因系统相册写入机制，保存入库耗时相对较长（如 732MB 视频约需 50 秒）。
  Known limitations:
  - Under extremely unstable network conditions, manual tapping of "继续" (Continue) may be required after automatic retries are exhausted;
  - After downloading very large video files, saving into the system gallery takes noticeable time due to Android MediaStore copy mechanics (~50s for a 732MB video).

### 解析器 / Parser

- parser 1.4.17（`manifestVersion` 14，只走解析器通道，不随 App 版本发布）：已登录但会话失效时不再一律报「该帖子不存在、私密或已删除」。小红书与 Instagram 各自区分两类页面信号——平台自己的「内容不存在 / 无法查看」提示仍按原样回答 `PRIVATE_OR_UNAVAILABLE`；而登录表单、登录提示或跳转到登录页说明是会话失效，回答 `LOGIN_REQUIRED` 并显示「登录可能已失效，请重新登录」，用户可以直接去登录后重新解析。两类信号都读不到时保持 1.4.16 的原有答案。没有新增错误码，仍在用旧版 App 的设备看到的是同一个 `LOGIN_REQUIRED` 与「去登录」按钮，提示文案用解析器给的这一句。
  Parser 1.4.17 (`manifestVersion` 14, parser channel only — no App release): a signed-in device whose session has expired is no longer always told 该帖子不存在、私密或已删除. Xiaohongshu and Instagram now tell two kinds of page signal apart — the platform's own 内容不存在 / 无法查看 notice keeps answering `PRIVATE_OR_UNAVAILABLE`, while a login form, a login prompt or a redirect to the login page means the session is gone, which answers `LOGIN_REQUIRED` with 登录可能已失效，请重新登录 so the user can sign in and parse again. When neither signal is readable the pre-1.4.16 answer stands. No error code was added: an older App sees the same `LOGIN_REQUIRED` and its 去登录 button, showing the engine's own sentence.
- 小红书帖子链接被重定向回首页（`/explore`）或登录页时，解析器不再把它当普通失败：App 未登录时回答 `LOGIN_REQUIRED` 并提示先登录，App 认为已登录时按会话失效提示重新登录。同时所有钩子在任何页面状态下都返回 App 能识别的结构——文档正在被替换、模块无法判断时返回 `INVALID_PAGE` 等已有错误码，不再抛异常，界面不会再出现 `FormatException: Invalid parser hook result` 这类原始异常文案与非登录的「重试」。
  When a Xiaohongshu note link is redirected back to the home feed (`/explore`) or to the login page, the parser no longer treats it as an ordinary failure: a signed-out App gets `LOGIN_REQUIRED` with the sign-in prompt, and an App that believes it is signed in gets the expired-session prompt. Every hook now also answers a shape the App recognises in any page state — a document being replaced, or a module that cannot tell, answers an existing code such as `INVALID_PAGE` instead of throwing, so raw text such as `FormatException: Invalid parser hook result` with a bare 重试 can no longer reach the screen.
- 小红书图片（含实况的静态图）由解析器直接给出 `imageView2/format/jpg/q/100` 的全质量 JPEG 候选，排在其他 JPEG 候选与原图之前；服务端只转 `format/jpg` 会重编码到约四分之一体积，`/q/100` 才回到原图大小与分辨率。视频候选与其他平台不变。v1.11.0 已在派生后按最终 URL 去重，v1.10.3 会因候选集里已有同一地址的 JPEG 转码而不再派生，v1.10.2 本就不派生——三个版本的候选列表、排序与请求策略均已验证，同一地址不会被请求两次。
  Xiaohongshu stills (including a Live photo's still) now carry the CDN's full-quality JPEG transcode `imageView2/format/jpg/q/100` from the parser itself, ahead of every other JPEG candidate and of the stored original: `format/jpg` alone re-encodes down to about a quarter of the bytes, and only `/q/100` comes back to the original size and resolution. Video candidates and other platforms are unchanged. v1.11.0 already deduplicates by final URL after derivation, v1.10.3 stops deriving because the candidate set already holds a JPEG transcode of that address, and v1.10.2 never derived — candidate lists, ordering and the request policy were verified on all three, so no address is requested twice.

## [1.11.0] - 2026-11-16

### 新增 / Added

- 历史页瀑布流（帖子与全部两种模式）改为懒加载：只为可见区域附近的卡片构建卡片并请求本机缩略图，卡片高度由封面宽高比直接算出，不再为测量高度而构建屏幕外的子项。平衡布局规则（左列不短于右列、打平放左、布局确定）与「全部」的错位网格顺序均不变。
  Both history waterfalls (帖子 and 全部) are now lazy: only cards near the viewport are built and ask for a local thumbnail, and a card's height comes from its cover's aspect ratio instead of building off-screen cards to measure them. The balanced rules (left column never the shorter one, ties to the left, deterministic) and the 全部 staggered order are unchanged.
- 无网络时开始下载会提示「当前无网络，联网后自动开始」，任务照常排队；等待期间卡片、下载面板与通知显示「等待网络…联网后自动继续」并保留「取消」，联网后自动继续。等待网络不算失败，不生成失败快照；网络状态只用于显示，不改变下载器的排队与重试逻辑。
  Starting a download without a connection now says 当前无网络，联网后自动开始 while the batch is queued as usual; while it waits, the card, the panel and the notification say 等待网络…联网后自动继续 and keep 取消 available, and it continues by itself once the connection is back. Waiting for the network is not a failure and takes no snapshot; the connection state is display-only and never changes queuing or retry behaviour.
- 历史页「创作者」模式右上角新增排序菜单：帖子数、最近保存时间、名称，每种可升序或降序；默认「最近保存」降序，选择会记住。排序只在已加载的分组数据上做内存排序，不额外查询数据库。名称排序规则固定：忽略大小写、未知作者排最后、数字按数值（`2` 在 `10` 前）、其后依次为拉丁字母、中日韩字符（按 Unicode 码位）、其他符号与 emoji；同值时按最近保存降序。
  The history page's 创作者 view has its own sort menu: post count, latest save time and name, each ascending or descending, defaulting to latest-save descending and remembered across launches. Ordering is an in-memory sort over the groups already loaded, with no extra database query. Names follow a fixed rule: case-insensitive, unknown authors last, digits compared as numbers (`2` before `10`), then Latin, then CJK by code point, then symbols and emoji; ties fall back to newest save.
- 帖子模式瀑布流改为平衡布局：每张卡片放进当前较矮的一列，两列高度差不超过 8dp 视为打平并放左列；分组结束时若右列更长则整组左右对调，保证左列不短于右列。放置只由卡片高度决定，滚动或刷新不会重排已经显示的卡片。
  The 帖子 waterfall now uses a balanced layout: each card goes into the shorter column, a difference of at most 8dp counts as a tie and goes left, and a group that would end with the right column taller is mirrored so the left column is never the shorter one. Placement depends only on card heights, so scrolling or refreshing never reshuffles cards already on screen.
- 备份会记录外部文件夹自动备份的开关与文件夹显示名（不含授权本身）。恢复这类备份后会询问是否继续自动备份到该文件夹，确认后由系统文件夹选择器重新授权，授权成功才开启；旧备份照常恢复、不弹提示。
  Backups now record the automatic folder-backup switch and the folder's display name (never the grant itself). Restoring such a backup asks whether to keep backing up to that folder; the system folder picker re-authorises it and only a successful pick switches it on. Older backups restore as before, without a prompt.
- 某次下载批次出现失败时，自动把该批次前 200 行到结束的日志另存为脱敏快照（App 私有目录，最多 10 份）；「我的 → 日志」新增「下载失败日志」，可查看与导出这些快照。
  A download batch that ends with failures now saves a redacted snapshot of the log around it (200 lines before the batch through its end, app private directory, at most 10 files). 「我的 → 日志」 gains 「下载失败日志」 to view and export them.
- 浏览页闭环（v1.11 第二批）：帖子的每个媒体项区分「在本机 / 不在本机 / 已删除」三种状态。不再在本机的项在本地浏览器里显示裂图占位 + 「不在本机」+「重新下载这张」，帖子底部给出「重新下载缺失的 N 张」一次重下全部缺失项；顶部计数改为「原始位置 / 原始总数」（如 3/8），全部缺失的帖子也能进入浏览页并提示「未找到可查看的媒体文件」。重新下载会重新解析原帖、打开预览选择页并只预选缺失项（Live 整对重下）；原帖已删除、需要登录或已没有这些项时明确提示且不改动记录。浏览页还支持「删除这张」：默认仅删除记录并可撤销，或同时删除相册文件（走系统确认、不可撤销），删光后询问是否删除整个帖子记录。
  Closing the browsing loop (v1.11 second batch): every media item of a post is now in one of three states — in the album, not on this device, or deleted in the app. An item that is no longer on the device shows a broken-file placeholder with 不在本机 and its own 重新下载这张 in the local browser, the bottom bar offers 重新下载缺失的 N 张 for all of them, the top counter reads original position over the post's original total (e.g. 3/8), and a post whose items are all gone still opens, with 未找到可查看的媒体文件 as a notice. Re-downloading parses the post again, opens the preview selection with only the missing items ticked (a Live photo is re-downloaded as a pair) and says plainly when the post is gone, needs a login or no longer holds those items, without touching the record. The viewer can also delete a single item: record only (default, undoable) or together with the album file (system confirmation, not undoable), and it asks whether to drop the post record once nothing is left.
- 备份 v2 增加每个文件的在本机状态（在本机 / 不在本机 / 已删除）：恢复后已删除的项仍为已删除，不会被当作缺失，也不会被计入「会恢复的文件数」；旧备份没有该字段时按原行为处理。
  A schema-v2 backup now records the on-device state of every file (in the album, missing, or deleted in the app): after a restore a deleted item is still deleted — never counted as missing and never promised by the restore preview — and a backup written before the field existed restores exactly as it used to.

### 修复 / Fixed

- 下载进度与结果一律按「项」计数，不再按「文件」：实况的静态图与视频合计为 1 项，悬浮球、通知栏标题、App 内下载面板、下载队列与完成/失败提示显示的都是「选了 8 项」而不是「11 个文件」（此前 11 项的帖子选了 8 项、其中 3 项是实况，悬浮球显示 x/11，看起来像选错了）。一项只有在它的所有文件都保存成功后才算完成，实况任一半失败，该项计为失败（「N 项失败」）。日志仍按文件计数，并同时给出 `items=`。
  Every download number now counts items instead of files: a Live photo's still and motion clip are one item, so the floating bubble, the notification title, the in-app panel, the download queue and the completion / failure prompts all read 8 items selected rather than 11 files (an 11-item post with 8 items selected, three of them Live photos, used to show x/11 on the bubble and looked like the wrong items had been picked). An item only counts as done once all of its files are in the album, and one failed half fails the item (N 项失败). The log keeps counting files and adds `items=` beside them.
- 同一媒体地址只尝试一次：候选地址在派生与排序之后按最终 URL 去重。解析器接下来会自己给出 `imageView2/format/jpg/q/100` 的 JPEG 原图候选，而 App 也会从同一地址派生它——现在两者无论哪一侧先给出，一项都不会为同一份字节花掉两次尝试。
  The same media address is now tried once: candidates are deduplicated by their final URL after derivation and ranking. The parser release that follows hands out the `imageView2/format/jpg/q/100` JPEG original itself, while the App derives the same candidate from the same address — whichever side delivers it, an item never spends two attempts on the same bytes.
- 修复多图帖子下载被判为「开始下载失败」的回归：上一版给「开始批次」加了 10 秒截止时间，而开始批次要对每个文件做一次存储预检，耗时随文件数增长，于是 8 张以上的帖子必然超时——用户看到「开始下载失败，请重试」和「全部已在本地」，悬浮球还不显示 x/N，而批次其实仍在下载。现在批次一旦进入队列就算「已开始」：立即发出开始与进度、悬浮球从第一个文件起显示 x/N，其余预检在后台继续；截止时间只留给本应很快的步骤（读设置、网络状态、解析器与下载器初始化），超时一律按安全默认值继续，不会报失败、不会写空记录、也不会停止进度上报。
  Fixed a multi-image post being reported as 开始下载失败: a fixed 10-second deadline sat on starting a batch, while starting one does a storage precheck per file, so a post with 8 or more images always timed out — the user was told 开始下载失败，请重试 and then 全部已在本地, the bubble showed no x/N, and the batch kept downloading anyway. A batch now counts as started the moment it is queued: the start and its progress go out at once, the bubble counts from the first file, and the remaining prechecks continue in the background; deadlines are kept only for steps that should be quick (settings, connection state, parser and downloader start) and a timeout there continues on safe defaults without reporting a failure, writing an empty record or stopping progress.
- 首页「最近保存」不再显示「0 个文件」：下载开始时会先写一条没有文件的占位记录，首页照原样把它渲染成「0 个文件」；首页现在只列出至少保存了一个文件的帖子，历史页仍保留下载中的占位与失败记录。
  最近保存 no longer shows 0 个文件: a download writes a file-less placeholder as soon as it starts and the home list rendered that as 0 个文件; the home list now lists only posts with at least one saved file, while the history page keeps the in-progress placeholder and a failed post with its retry.
- 预览页实况长按更跟手：全屏大图停留约 0.5 秒后就预加载当前这张的动态视频，长按时立即开始；尚未就绪时 LIVE 角标显示加载指示，就绪后仍在按住即开始播放，松手即取消，只预加载当前页、离开即释放。
  A live photo in the fullscreen viewer now plays without the wait: the motion clip of the photo in view is prepared after about 0.5 s of dwell, so a long press starts at once; if it is not ready yet, the LIVE badge shows a loading indicator and playback begins as soon as the clip arrives, still while holding — releasing cancels, only the current page is prepared, and leaving it releases the clip.
- 修复后台引擎空闲销毁后重建、悬浮球再次提交时任务停在「准备中」不动的问题：原先前台与后台两个引擎各自手写要注册的原生通道，重建后的引擎可能在通道或插件上停在一次永不返回的等待里，而提交路径上没有任何一步有超时或日志。现在两个引擎都通过同一处注册全部共用通道（连通性回调也会随引擎重建重新挂载），提交路径的每一步（收到 → 读取设置 → 网络状态 → 解析器与下载器初始化 → 解析 → 批次开始）都有日志与截止时间，超时后按安全默认值继续（网络状态未知按在线处理，设置读不到就用默认值），失败也不再把整个任务卡死。
  Fixed a submitted task freezing on 准备中 after the background engine had been destroyed for being idle and rebuilt: the foreground and background engines each listed the native channels they registered by hand, so a rebuilt engine could end up waiting forever on a channel or plugin, and no step of the submit path had a deadline or a log line. Both engines now register the shared channels from one place (the connectivity callback is re-attached with the engine), every step of the submit path — received, settings, network, parser and downloader start, parse, batch start — logs and has a deadline, a timeout continues on safe defaults (an unknown connection counts as online, unreadable settings fall back to the defaults), and a failed step no longer stops the whole task.
- 修复远程预览进入全屏大图后，实况图长按变成切换选中而不是播放动效的问题：多选状态下那层「点图片即选中」的透明层原先不透明，把按压整个抢走，长按被当成一次点击；实况图现在自己处理点击与长按（长按播放、多选时单击选中），普通图片与视频保持原有规则，预览宫格里长按选中不变。
  Fixed a live photo's long press toggling the selection instead of playing the clip in the remote preview's fullscreen viewer: the transparent 「a tap selects」 layer used while multi-select is active was opaque, took the whole press away from the picture and let the long press arrive as a tap; a live photo now handles both gestures itself (long press plays, a tap selects while selecting), ordinary stills and videos keep their existing rules, and long press in the preview grid still selects.
- 修复历史页滚动位置：三种模式各自记住自己的位置，切换回来时等目标列表有了高度再恢复（不再被压回顶部）；作者、平台、搜索词任何筛选变化与任何排序变化（含创作者模式的排序与升降序）都回到顶部，清除筛选回到无筛选时原来的位置；下拉刷新、后台新增或删除记录、从大图返回列表都保持当前第一张可见卡片不动；瀑布流与列表互换时让切换前第一张完整可见的帖子留在原位；任何超出列表范围的位置回到顶部而不是停在末尾。位置按「模式 + 筛选条件 + 排序」分别记录。
  Fixed the history page's scroll positions: each of the three modes remembers its own place and a switch restores it only once the target list has a height (it is no longer clamped back to the top); any change of author, platform or search, and any change of order (including 创作者 mode's own order and direction) starts at the top, while clearing a filter returns to where the unfiltered list was left; a pull-to-refresh, a background add or delete and returning from the viewer all keep the first visible card in place; switching 瀑布流 ↔ 列表 keeps the first fully visible post where it was; a position outside the list becomes the top instead of parking at the end. Positions are recorded per mode + filter + sort.

- 大图浏览页底部操作栏改为「有选中就作用于选中项」：无选中时重新下载 = 重新解析并默认全选，删除 = 删当前项，分享 = 分享当前项；有选中时重新下载只预选选中的项（原帖已没有的项给出提示），删除走同一个弹窗删掉全部选中项（仅删除记录可整批撤销），分享一次分享全部选中项并跳过「不在本机」的项（附提示）。三个图标在有选中时右上角只显示选中数量数字（不套红色圆盘）；「打开原帖」收进「更多」，此按钮为竖排三点、不再有圆盘底图，弹出的菜单文字小一号且右侧留白很小。底部的「重新下载这张」移除（「不在本机」占位页上的保留）。所有按钮统一 48dp 高、图标与文字垂直居中，既有的防溢出退让顺序与长按提示、无障碍标签不变。
  The fullscreen viewer's bottom bar is now selection-driven: with nothing selected 重新下载 re-parses the post with everything selected, 删除 deletes the page in view and 分享 shares it; with a selection 重新下载 preselects exactly what was chosen (saying which items the post no longer has), 删除 deletes the whole batch through the same one dialog (record-only deletions undo together) and 分享 shares every selected item at once, skipping the ones that are not on the device and saying how many. The three icons show the number of selected items as a bare number in the corner (no red disc); 打开原帖 moved into 更多, whose button is now a plain vertical ellipsis with no disc behind it and whose menu entries read a size smaller with only a little room left on the right, and 重新下载这张 left the bar (the one on the 不在本机 placeholder stays). Every button is 48 dp high with icon and text vertically centered, and the existing retreat order, tooltips and semantics labels are unchanged.
- 大图浏览页多选：右上角圆圈切换当前项并进入多选，多选状态下点图片切换选中，底部缩略图长按也能切换该项的选中（再次长按取消）；普通图片长按进入多选，实况图长按仍是播放动效、不会触发多选；顶部提供「全选」与「取消选择」。
  Multi-select in the viewer: the circle in the top right toggles the page in view and enters multi-select, a tap on the picture toggles the selection while selecting, and a long press on a bottom thumbnail ticks that item and a second long press unticks it. A still picture enters multi-select on a long press while a Live photo's long press still plays its motion clip and never selects, and 全选 / 取消选择 sit beside the circle.
- 大图浏览页顶部计数改为「本页位置 / 本页项数」与原帖索引并列，如「1 / 3」+ 半透明胶囊里的「2 / 8」：前者是当前项在本浏览页中的位置与本页项数（含「不在本机」占位，不含已删除与从未下载，删除即时收缩、撤销恢复），后者显示原帖位置与原帖总数，不受删除影响，只在重新解析成功时更新。两者始终同时显示（即使相同），数字与斜杠之间、两个索引之间都留了间隔，原帖索引不再带括号，而是套一个与操作按钮同色的半透明椭圆底图（与按钮圆盘一样用 12% 白）；原帖总数变少、某项原位置超出新总数时该胶囊显示「— / 新总数」，不再崩溃。
  The viewer's top counter now puts the page's place over this browser's item count beside the post's own index, e.g. 1 / 3 plus 2 / 8 in a translucent pill: the first is the page's place and the item count of this browser (placeholders included, deleted and never-downloaded items not), so a delete shrinks it at once and an undo restores it, while the second is the item's place and the post's total, untouched by deletes and only updated by a successful re-parse. Both are always shown, even when they agree, with a space around each slash and between the two numbers; the post's index has no brackets and sits in a translucent stadium pill tinted like the round action buttons (12% white). A post that came back shorter shows — / new total inside the pill instead of a stale place and never crashes.
- 大图浏览页底部操作栏改为纯图标（删除、打开原帖、分享、保存/下载、重新解析），每个图标都有长按提示与无障碍标签；缺失项按钮保留文字「补下缺失(N)」并只在有缺失时出现。「点右上角选择」提示在空间不足时自动隐藏，按钮按「先隐藏提示、再缩小间距、最后把次要图标收进「更多」」的顺序退让，任何宽度都不再溢出，分享/保存始终可见。
  The fullscreen viewer's bottom bar is now icons only (delete, open the post, share, save / download, re-parse), each with a long-press tooltip and a semantics label; the missing-items button keeps its words as 补下缺失(N) and appears only when something is missing. The 点右上角选择 hint hides itself when the width is short, and the buttons retreat in a fixed order — hide the hint, tighten the gaps, then fold the secondary icons into 更多 — so the bar never overflows and 分享 / 保存 stay visible.
- 修复无网络时 App 内直接下载（TikTok 等站点声明 `transport: session` 的会话内传输，以及需要登录会话的媒体）把断网当内容错误的问题：飞行模式下载 TikTok 视频时首条即 `reason=CONTENT`、批次以 0 文件结束并写出失败快照，恢复网络也不继续。现在连接类失败（无网络、DNS 失败、连接被拒、连接重置、超时、TLS 握手失败）单独归类，任务进入「等待网络」状态：界面显示「等待网络…联网后自动继续」，联网后自动继续；不计入失败、不写失败快照、不消耗重试次数。后台下载器路径在系统报告离线时同样进入该状态，最终放弃时记为 `NETWORK` 而不再是 `CONTENT`。
  Fixed the in-app download paths treating a missing connection as a content error (TikTok and any site declaring `transport: session`, plus media that needs a login session): a TikTok video in airplane mode failed on its first line as `reason=CONTENT`, ended the batch with 0 files, wrote a failure snapshot and never continued. Connectivity failures (no network, DNS, refused, reset, timeout, TLS handshake) are now classified on their own and the file waits: the UI says 等待网络…联网后自动继续 and it continues by itself once the connection is back, without counting as a failure, without a snapshot and without spending an attempt. The background path enters the same state when the system reports offline and reports `NETWORK` (never `CONTENT`) when it finally gives up.
- 修复下载前置检查 `preflight` 在网络不可达或探测失败时仍记 `result=ok`、只留下 `size=-1` 的问题：现在只有在真正读到大小且空间足够时才记 `result=ok`，否则记 `result=unknown` 并给出固定原因（`offline`、`session`、`timeout`、`status_NNN`、`no_length`、`no_range`）。
  Fixed the download preflight claiming `result=ok` while `size=-1` when the probe could not run or failed. `result=ok` now needs a size that was really read and room for it; otherwise the line says `result=unknown` with a fixed reason (`offline`, `session`, `timeout`, `status_NNN`, `no_length`, `no_range`).
- 修复「不在本机」被误判为「已删除」的问题：只有相册查询成功并确认文件不存在时才标记「不在本机」；查询超时、出错或没有相册权限都不改变状态。不在本机的记录不再被自动清理，文件重新出现（例如从回收站恢复）时自动回到「在本机」；从未下载过的项不显示，卡片的文件数只算在本机的项。
  Fixed 「不在本机」 being treated as a deletion: an item is only marked missing when the album query succeeded and confirmed the file is not there, and a timeout, an error or missing permission never changes a state. Missing records are no longer cleaned away and go back to in the album by themselves when the file reappears (e.g. restored from the trash); items that were never downloaded stay hidden and a card's file count only counts the items on the device.

- 修复真机上大量本机缩略图请求同时发出、成批超时的问题（真机日志中一次 625 条 `local_decode_failed`、在途请求峰值 416，而屏幕只有十几张卡片）：历史页瀑布流原先必须构建整个日期分组的全部卡片才能知道组高度，现在改为两列并排的懒加载列表，只构建视口附近的卡片，也就只为这些卡片请求缩略图。实测 200 个帖子的一组：初次构建 4 张卡片、快速滑动后 6 张，在途请求数与已构建卡片数相同。
  Fixed off-screen cards flooding the local thumbnail pipeline on real devices (625 `local_decode_failed` lines and an in-flight peak of 416 requests in one device log, while a dozen cards were on screen): a date group used to build every one of its cards just to learn its height, and now renders as two side-by-side lazy lists that build only the cards near the viewport — and only those ask for a thumbnail. Measured on a 200-post group: 4 cards built at first, 6 after a fast flick, with in-flight requests equal to the cards that exist.
- 修复真机上一条 `ThumbStat` 10 秒统计都没有输出的问题：原先在途请求清零就停掉计时器，而一次洪泛的请求全部在 5 秒超时、10 秒窗口还没到就先清零，统计随之丢失；现在一个突发结束时立即输出该窗口的统计并停止计时器，同时保留进行中的 10 秒统计。
  Fixed the missing `ThumbStat` 10 second summaries on real devices: the timer was cancelled as soon as nothing was in flight, and a flooded batch gave up at 5s — before the first 10s tick — so the summary never printed. A burst that ends now reports its window immediately and then stops the timer, while the periodic summary stays for work in flight.
- 修正 `queue_timeout` / `system_timeout` 的判定：改为按请求发出时已经在排队的请求数判断，请求洪泛时不会再出现 400+ 在途却整批判为 `system_timeout` 的情况；统计行同时给出该窗口的在途峰值 `max_inflight`。
  The `queue_timeout` / `system_timeout` split now looks at how many requests were already waiting when a request was issued, so a flood can no longer report 400+ in flight yet call every timeout `system_timeout`; the summary line also reports the window's in-flight peak as `max_inflight`.
- 下载失败日志的 `candidate=` 字段改为候选序号/候选总数，不再出现 `candidate=3/1`、`candidate=11/4`（此前分子是重试次数）；重试次数单独记为 `attempts=`。
  The `candidate=` field of the download log now shows candidate position over total candidates instead of the retry counter, so `candidate=3/1` and `candidate=11/4` can no longer appear; the retry count is logged separately as `attempts=`.

### 诊断 / Diagnostics

- 修复真机上一条 `[ModeSwitch]` 都没有输出的问题：这行原先要求「整个 App 在途的缩略图请求为 0」才输出，只要有一个别处的请求不返回或跨过切换，条件就永远不成立，再次切换还会把它静默丢弃。现在只等这一次切换自己发出的请求结束（并有 10 秒上限），每次切换都必然输出一行；超时或提前切换的以 `timed_out=1` / `superseded=1` 标注。`ThumbStat` 的在途口径不变。
  Fixed `[ModeSwitch]` never appearing at all on real devices: the line used to require that no thumbnail request anywhere in the app was in flight, so a single unrelated or long-lived request kept the condition false forever, and switching again dropped the probe silently. It now waits only for the requests its own switch issued (bounded by 10 seconds) and every switch reports exactly one line, marked `timed_out=1` or `superseded=1` when it did not settle; the `ThumbStat` in-flight accounting is unchanged.

- 本机缩略图请求新增「发出时已在排队的请求数」(`concurrent_at_issue`) 与统计窗口的在途峰值 (`max_inflight`)，用于区分「排队拥堵」和「系统调用不返回」；统计行在突发结束时立即补发一行，不再因为请求在 10 秒内全部结束而整段丢失。加载、超时与回退行为不变。
  Local thumbnail requests now record how many requests were already waiting when they were issued (`concurrent_at_issue`) and the window's in-flight peak (`max_inflight`), which separates queue congestion from a platform call that never answers; a burst that ends inside a window now reports that window instead of losing it. Loading, timeout and fallback behaviour is unchanged.
- 本机缩略图超时日志补充缩略图 key、等待时长、超时阈值、更早未返回的请求数及其最长等待和在途请求数，并区分「排队超时」与「系统调用超时」；每 10 秒输出一行统计（成功/超时/平均耗时/在途）。加载、超时与回退行为不变。
  Local thumbnail timeout logs now carry the thumbnail key, the wait, the timeout, how many older requests are still unresolved and for how long, and the in-flight count, and separate queue timeouts from system call timeouts; a one-line summary every 10 seconds reports successes, timeouts, average time and in-flight requests. Loading, timeout and fallback behaviour is unchanged.

## [1.10.3] - 2026-11-12

### 修复 / Fixed

- 启动时比较 App 内置的 parser 清单与已下载的在线版本，启用 `manifestVersion` 较高的一份：此前只要设备下载过在线 parser 就永远使用它，APK 里更新的解析器永远不会生效（真机日志 `activeVersion=1.4.15 activeManifest=11` 而 `builtinManifest=12`）。内置版本同样经过校验（APK 签名 + 清单结构与 parser 哈希），选择结果写入一行 `[ParserUpdate] event=select builtin=… stored=… chosen=… reason=…`。
  Startup now compares the parser manifest bundled in the App with the downloaded one and uses whichever has the higher `manifestVersion`: a device that had ever downloaded a parser kept using it forever, so a newer parser inside the APK never took effect (device log showed `activeVersion=1.4.15 activeManifest=11` while `builtinManifest=12`). The bundled manifest is verified the same way (APK signature plus manifest structure and parser hash), and the choice is logged as one `[ParserUpdate] event=select builtin=… stored=… chosen=… reason=…` line.
- 选中内置 parser 时防回滚水位线同步提升到该版本，之后在线通道发来同号同内容的版本按「相同」处理（`result=same reason=same_as_builtin`），不再报冲突；同号但内容不同时保持现状并记录 `reason=same_sequence_different_content`，不启用另一份。
  When the bundled parser wins, the anti-rollback watermark rises with it, so a later online release with the same sequence and the same signed content counts as a match (`result=same reason=same_as_builtin`) instead of a conflict; a same-sequence release with different content keeps the current source and is logged as `reason=same_sequence_different_content`.
- 某站点的登录状态变化（登录成功、退出、检测到会话失效）时清除该站点的解析缓存，日志 `[ParseCache] event=cleared site=… reason=login|logout|session_invalid`；此前 Instagram 登录后仍会命中登录前的封面结果，需要悬浮球重新解析才正确。
  A site's parsed cache is now cleared whenever its login state changes — a confirmed login, a logout, or a detected expired session — logged as `[ParseCache] event=cleared site=… reason=login|logout|session_invalid`. Before this, Instagram kept answering with the cover parsed before login, and only a manual re-parse from the floating ball got the real media.
- 解析失败与降级结果（例如登录墙上仅有的封面图）不再写入解析缓存（`[ParseCache] event=degraded reason=og_cover_only`）；解析过程中若登录状态变化，这一次的结果照常显示但不会写入缓存。
  A failed parse and a degraded answer (for example the only cover a login wall exposes) are no longer written to the parse cache (`[ParseCache] event=degraded reason=og_cover_only`); a parse whose site changed login state while the page was loading is still shown but never published to the cache.
- 历史页与首页的「刷新」一定重新解析：强制刷新不再并入正在进行的缓存命中请求；命中缓存的日志仍为 `ParseCache event=hit`。
  「刷新」 in history and on the home page always re-parses: a forced refresh no longer joins an in-flight task that is about to answer from the cache. A cached answer still logs `ParseCache event=hit`.

- 保存时不接受本机无法显示的 HEIC / AVIF 原图：iPhone 写的带透明通道的 HEIC（alpha 辅助图）在 Android 9–12L（SDK 28–32）上无法显示，这类原图不再保存进相册，改为优先使用 jpg 全质量转码（`imageView2/format/jpg/q/100`，原尺寸），全部原图候选都不可用时才退回预览图并标「非原图」。HEIC 的判定改为只读文件头（`ftyp` / `meta` / `iinf` / `iref` / `auxC`），不调用系统解码器，因此不会把解码通道占住；Android 13 及以上交给本机解码器判断，独立线程、带超时，超时按「未知」处理（既不拒收也不判为缺失）。AVIF 仍走原生解码自检（BitmapFactory / ImageDecoder，只取边界并小尺寸采样）。日志 `result=rejected:undecodable_on_device`。
  A HEIC / AVIF original this device cannot display is no longer saved: an iPhone HEIC that carries an alpha auxiliary image cannot be shown on Android 9–12L (SDK 28–32), so such an original no longer reaches the album and the Xiaohongshu CDN's full-quality jpg transcode (`imageView2/format/jpg/q/100`, original pixel size) is preferred instead; only when every original candidate fails does the item fall back to the preview still, marked 「非原图」. A HEIC is now decided by reading its container header (`ftyp` / `meta` / `iinf` / `iref` / `auxC`) and never by calling the platform decoder, so nothing can hold the decode channel; Android 13 and later ask the device decoder instead, on its own thread under a timeout, and a timeout counts as "unknown" — the file is neither rejected nor treated as missing. AVIF still goes through the native decode check (BitmapFactory / ImageDecoder, bounds plus a small sampled decode only). Logged as `result=rejected:undecodable_on_device`.
- jpg 原图优先，并新增小红书 CDN 的 JPEG 原图候选（`imageView2/format/jpg/q/100`，原尺寸），排在 HEIC 原图之前；实测 `format/jpeg` 与 `format/jpg` 字节一致，仅 `format/jpg` 会把 1290×1608 的图压到约 245KB，加 `/q/100` 后回到约 1.03MB，与 1.01MB 的原始字节接近。
  JPEG originals are preferred, with an extra Xiaohongshu CDN JPEG original candidate (`imageView2/format/jpg/q/100`, original pixel size) ranked before the HEIC original: `format/jpeg` and `format/jpg` return identical bytes, while plain `format/jpg` re-encodes 1290x1608 down to about 245KB and adding `/q/100` restores about 1.03MB against the 1.01MB stored original.
- 对连接重置与超时的重试由 1 次提高到最多 3 次指数退避（0.6s、1.2s、2.4s）再换下一个候选；预检改用与正式下载相同的 GET + Range 请求、同一套请求头（浏览器 UA、`Accept-Encoding: identity`），使预检与下载在 CDN 侧不再像两个不同客户端。
  Retries on a connection reset or timeout went from one to up to three exponential backoffs (0.6s, 1.2s, 2.4s) before switching candidates. The preflight now uses the same GET + Range request and the same headers as the download (browser User-Agent, `Accept-Encoding: identity`), so the CDN no longer sees the preflight and the transfer as two different clients.
- 修复同一帖子序号下旧封面图与新下载视频被当成一张实况的问题：图片与视频只有在双方 pair_id 一致、或由同一次下载写入时才配对，扩展名不同的旧文件不再顶替新文件的 assetId。
  Fixed an old cover still and a freshly downloaded video of the same post sequence being treated as one Live photo: a still and a clip only pair when both carry the same pair_id or were written by one download, and an older file of another extension no longer answers the new file's assetId lookup.
- 视频写入相册时显式写入时长与像素尺寸，写入后读回 DURATION 并在仍为 0 时触发一次扫描，日志打印导入前后的时长，避免相册显示 0 秒。
  A saved video now carries its duration and pixel size from the start; after publishing, DURATION is read back, a rescan is triggered when it is still 0, and the duration before/after is logged, so the album no longer shows a 0-second entry.
- 视频与实况播放失败时记录播放器错误类型（不含 URL），静态图不会再被当作视频交给播放器。
  Player failures now log the player error type (never the URL), and a still is never handed to the player as a video.
- 本地缩略图增加每项独立超时：单个文件解码失败或超时不再留白，回退到网络封面或占位图并记录 `[ThumbLoad] event=local_decode_failed`；不使用共享加载闸门，也不读取整份原图。
  Local thumbnails now have a per-item deadline: a file that fails or stalls falls back to the network cover or a placeholder and logs `[ThumbLoad] event=local_decode_failed`, without a shared gate and without reading a whole original.
- 已保存但本机无法解码的 HEIC 会在历史卡片上标注「本机无法显示此格式」，点开后可「重新下载」：先确认再删除相册中的旧文件，并按新规则替换该项；检测为后台只读、带超时、一次一个文件。此前这类旧帖子会让历史页卡死：缩略图排在一个永不返回的解码后面一直等待。
  A saved HEIC this device cannot decode is marked 「本机无法显示此格式」 on its history card, and opening it offers 「重新下载」: the old album file is deleted only after the user confirms, and the item is replaced under the new rules. The detection is a background, read-only, one-file-at-a-time pass with a timeout. Such a post used to stall the history page: every thumbnail behind a decode that never returned waited for it.
- 登录成功后错误卡片自动消失并重新解析当前链接，无需再点一次「解析」；`MEDIA_UNAVAILABLE`（解析器要求 App 具备相应能力）与 `LOGIN_REQUIRED`（会话失效）两种卡片都按此处理。
  A successful login now clears its error card and re-parses the current link on its own, with no second tap on 「解析」; this holds for both `MEDIA_UNAVAILABLE` (the parser needs a capability this App lacks) and `LOGIN_REQUIRED` (expired session).
- 删除帖子按真实文件数统计、先把相册 id 解析出来再请求删除，部分失败如实报告，删除后列表不再残留该帖。
  Deleting a post now counts its real files, resolves the album ids before requesting deletion, reports a partial failure as such, and leaves no stale post behind in the list.
- 尝试次数显示文件真实的预算，被自身策略拒绝即视为最终结果，不再出现 `attempt=5/3` 这类越界计数或同一条 220 次重复拒绝。
  The attempt counter now reports the file's real budget, and a rejection by the request policy is final, so `attempt=5/3` style overruns and the 220 repeated rejections of one item cannot recur.

- Instagram：当页面未返回完整媒体（登录失效或被限制）时，解析不再把网页分享封面（og:image）当作帖子媒体交出；reel/电视页或 /p/ 页仅拿到封面时返回错误，提示在“我的”页检查 Instagram 登录后重试；只有确认公开单图只能通过 og_meta 获取的情况才会先停止并报告，再决定是否标注“非原图”。
  When Instagram returns no complete media (login expired or limited), the parser no longer hands out the OpenGraph share cover (og:image) as the post media: a reel/video page or /p/ page with only a cover now fails and prompts the user to re-check Instagram login in "My", instead of presenting one cover as the whole post. Public single-image posts that can only be obtained through og_meta are reported first for a decision on keeping them marked as "non-original".
- 新增解析诊断日志 `[IgParse] source=api|graphql|embedded_json|og_meta mediaType=image|video|carousel items=N loginWall=0|1`，可区分数据来自接口、嵌入 JSON 还是 OpenGraph 元数据；`hook=probe` 对 Instagram 是无效探针，已改为空探针，不再把它当成 mismatch 记录。
  Adds parse diagnostics `[IgParse] ...` telling whether Instagram data came from the API/GraphQL, embedded JSON or OpenGraph meta; `hook=probe` is an invalid probe for Instagram and is now a null probe, no longer recorded as a mismatch.

## [1.10.2] - 2026-11-12

### 修复 / Fixed （build 59）

- 悬浮球下载的帖子不在历史页的回归。历史页把本页删除过的帖子记住到了会话结束，后来同一帖子又下载回来（`restoreDeleted`），记录留在数据库和「最近保存」里，历史页却永远过滤掉；读取开始于删帖之前的另一次读取也会被永久屏蔽。现在只屏蔽读取开始前的删帖，删帖条目在它服务过一次读取后就清除，恢复后的帖子按本次保存时间排序，与「最近保存」一致出现在「今天」；后台引擎写入后回到前台的读取若与写入重叠，会补一次读取，所以三种模式都会显示新帖子。
  A post downloaded with the bubble never reached the history page. The page remembered every post it deleted in the session and filtered it out of every later read — so a post deleted once and then re-downloaded (restoreDeleted) stayed invisible in history while showing up in the database and 「最近保存」, exactly as 1.10.x used to. The page now suppresses only the reads that started before a delete committed, and drops a delete as soon as one read has passed it; a re-downloaded post is dated by this save and appears in 今天 just like 「最近保存」. A resume read that overlapped the other engine's write runs again once it finishes, so 帖子 / 全部 / 创作者 all show the new post.
- 删除确认对话框的「同时删除相册中的 N 个文件」、删除结果提示、历史页顶部统计、帖子卡片与列表行、创作者卡片「N 帖 · N 个文件」、排序「文件最多」、备份预览「媒体文件」与恢复结果「恢复文件 / 不在本机」都改为按项计数：实况的静态图与视频是 1 项，文案改用「项」。系统删除确认仍把整个相册中的文件一起删（实况两半一起删），内部逻辑与日志仍按文件，仅附带 items=。
  Every user-visible count now counts items instead of files: the delete sheet's 同时删除相册中的 N 项, the deletion result prompt, the history page's statistics, post cards and list rows, the 创作者 card's N 帖 · N 项, the 项最多 sort, the backup preview's 媒体项 and the restore summary's 恢复媒体 / 不在本机. A Live photo's still and clip are one item; the wording uses 项 throughout. The system deletion still removes every related file (both halves of a Live photo together); internal logic and logs keep counting files.

## [1.10.2] - 2026-11-12
- HEIC / HEIF / AVIF / GIF 原图按原格式写入相册：当 `provenance=skipped` 时，原生导入链路不再执行任何依赖内嵌来源信息或限定容器格式的检查（inspectTarget、pair 校验、来源验证等），直接按文件真实 MIME 写入；实况 HEIC 静态图的配对只依赖历史行的 pair_id，不依赖文件内 XMP。
  Originals kept in their own format (HEIC / HEIF / AVIF / GIF): when provenance is skipped, the native import chain runs no check that depends on embedded provenance or restricts container format (inspectTarget, pair validation, provenance verification), and imports straight by the file's real MIME type. A Live photo's HEIC still pairs only through its history-row pairId, not through XMP in the file.
- 扩展原生导入链路的容器白名单：`ExportNames`、`PublicMediaWriter`、`ProvenancePairWriter` 均接受 gif、heic、heif、avif；来源信息可嵌入的容器集合保持不变。
  Extended the native import container whitelist: `ExportNames`, `PublicMediaWriter` and `ProvenancePairWriter` now accept gif, heic, heif, avif; the set of containers that can carry provenance is unchanged.

### 安装 / Install

- 与 v1.10.1 使用同一签名密钥，可直接覆盖安装，不必卸载旧版或清数据。Same signing key as v1.10.1, so this installs over it without uninstalling or clearing data.

## [1.10.1] - 2026-11-12

### 修复 / Fixed

- 修复小红书 Live 图的动态部分被存成无法播放的 .mp4（实际是 HEIC 图片）的问题：动态视频只使用视频地址，下载完成后按文件头确认实际类型，与预期不符的文件会被丢弃并换用下一个候选，扩展名与 MIME 类型按实际内容写入，图片不再被追加 MP4 的来源信息。
  Fixed Xiaohongshu Live photos saving the dynamic portion as an unplayable .mp4 (it is actually a HEIC image): the motion part now uses video URLs only, the downloaded file's real type is confirmed from its header, a file that does not match is discarded in favour of the next candidate, the extension and MIME type follow the actual content, and images no longer receive MP4 provenance.
- 修复 Live 图被当成两个文件的问题：图片与动态视频在下载写入历史时就带上配对标识，帖子卡片、首页“最近保存”和全屏查看器统一按同一规则配对，一对 Live 图计为 1 个条目、显示为 1 张（LIVE 标记，长按播放）。
  Fixed Live photos being shown as two files: the still and the motion clip now carry their pairing identity as soon as the download writes history, and the post card, the home "recently saved" list and the fullscreen viewer all pair with one shared rule, so a Live photo counts as one entry, shown as one still with the LIVE badge and long-press playback.
- 修复混合帖中实况静态图下载失败的问题：静态图取到 HEIC / AVIF 时不再被当作失败，按原格式保存并跳过来源信息，仍与动态视频配对；图片任务收到视频文件时改判该候选不合格并换下一个候选，而不是报“不支持的格式”。失败提示改为逐条可读文案（如“第3项实况的静态图保存失败”），通知、历史卡片和下载队列中不再出现原始异常（包括“Bad state: …”）。
  Fixed Live stills failing to download in mixed posts: a still that arrives as HEIC / AVIF is no longer treated as a failure — it is saved in its own format with provenance skipped and still pairs with its motion clip, and an image job that receives a movie now rejects that candidate in favour of the next one instead of reporting an unsupported format. Failures are reported as readable per-item text (e.g. "第3项实况的静态图保存失败") instead of raw exceptions (including "Bad state: …") in notifications, history cards and the download queue.
- 修复覆盖安装后自动备份设置丢失的问题：保存设置时不再移除备份文件夹，也不会用尚未加载完成的默认值把自动备份关掉；文件夹授权确实失效时保留开关与文件夹名，设置页与首页提示“备份文件夹授权已失效，点此重新授权”，重新授权仍打开原来那个文件夹，只有系统确认持久授权已消失才判定文件夹丢失。
  Fixed auto-backup settings being lost after a covered install: saving settings no longer drops the backup folder or switches auto-backup off from a snapshot that had not finished loading, and when the folder grant really is gone the switch and folder name are kept while the settings page and the home page show "备份文件夹授权已失效，点此重新授权" (backup folder permission expired, tap to re-authorize), re-authorizing the same directory; a lost folder is only declared once the system confirms the persisted grant is gone.
- 修复图片与 Live 静态图取到低清预览图的问题：画质优先，原图地址（ci / img / ci:jpg）按顺序尝试，HEIC / AVIF 原图按原格式保存（不写入来源信息，仍与动态视频配对），只有全部原图地址都失败时才使用预览图并标记“非原图”。
  Fixed stills (including a Live photo's still) being saved from a low-resolution preview: quality now comes first, original candidates (ci / img / ci:jpg) are tried in order, a HEIC / AVIF original is saved in its own format (without embedded provenance and still paired with its motion clip), and a preview is only used once every original candidate failed, keeping the "非原图" mark.
- 改进候选地址失败后的快速切换：一个候选失败后立刻换下一个，同一候选不会重复请求，每个候选只尝试一次（仍受全局尝试次数上限约束），失败项不再拖住其他项的下载。
  Improved fast failover when a candidate address fails: a failed candidate immediately moves on to the next one, the same candidate is never requested again, each candidate is tried once (still bounded by the overall attempt cap), and one failing item no longer holds up the others.
- 下载日志补充候选地址的主机类别（站点媒体 / CDN / 其他）与连接失败原因，不记录网址、主机名或查询参数。
  The download log now records the candidate host class (site media / CDN / other) and the connection failure cause, without writing the URL, host name or query string.

### 已有错误文件的处理 / Files already saved wrongly

- 本版本不会自动处理已经保存的错误文件，请在相册中手动删除。识别方法：文件名以 `.mp4` 结尾、在相册中显示为 0 秒、点开后无法播放。删除后重新下载该帖子即可得到正常的 Live 图与动态部分。
  This version does not touch files that are already saved; please delete them in your gallery yourself. How to recognise them: the name ends in `.mp4`, the gallery shows a 0-second video, and it does not play. Downloading the post again afterwards gives a correct Live photo and motion part.

## [1.10.0] - 2026-11-11

### 新增 / Added

- 增加小红书中国大陆与海外账号登录入口，并分别显示已验证的登录状态。
  Added separate login entry points for Xiaohongshu mainland China and overseas accounts, each displaying its verified login status.
- 增加 Instagram 帖子 AI 标注识别与显示。
  Added recognition and display of AI labels on Instagram posts.
- 增加 TikTok 视频封面及悬浮球 Live 预览，支持从悬浮球打开 App 观看受限视频。
  Added TikTok video covers and Live Photo previews in the floating overlay, with an option to open restricted videos in the app.

### 修改 / Changed

- 改进解析规则在线更新，兼容性检查或更新失败时继续使用可用规则。
  Improved online parser updates, retaining working rules when compatibility checks or updates fail.
- 改进备份格式，保留原帖链接与失败状态、不再保存易失效的媒体链接，并兼容恢复旧备份。
  Improved backups to retain original post links and failure states without storing short-lived media links, while keeping older backups restorable.
- 恢复备份时显示处理进度，并更谨慎地匹配本机相册文件。
  Added restore progress and more cautious matching of files in the local gallery.
- 改进多入口共享预览与缩略图加载，减少重复解析和滚动等待。
  Improved shared previews and thumbnail loading across entry points to reduce repeated parsing and scrolling delays.
- 改进小红书原图选择，对未达到原帖声明尺寸的图片提示“非原图”。
  Improved original-image selection on Xiaohongshu and added a warning when images are smaller than the dimensions declared by the post.
- Instagram 来源信息不再将可变的用户名作为稳定作者标识。
  Instagram provenance information no longer treats mutable usernames as stable author identifiers.

### 修复 / Fixed

- 修复小红书及 TikTok 部分短链解析失败、小红书缺少分享凭据时提示不明确的问题。
  Fixed parsing failures for some Xiaohongshu and TikTok short links and unclear messages when Xiaohongshu share credentials are missing.
- 修复部分受限 X 帖子未使用已有登录状态，以及部分小红书视频下载后缺少音轨的问题。
  Fixed some restricted X posts not using the existing login session and some downloaded Xiaohongshu videos missing audio.
- 修复历史文件重复计数、扫描覆盖新下载文件，以及删除后重新保存仍显示旧文件的问题。
  Fixed duplicate history file counts, scans overwriting newly downloaded file records, and stale files appearing after deletion and re-saving.
- 修复历史分组标题叠加、排序后布局异常及部分读取或刷新卡顿问题。
  Fixed overlapping history group headers, layout issues after sorting, and some stalls during reading or refreshing.
- 修复已保存媒体预览误走网络、默认误选图片及部分视频画面拉伸问题。
  Fixed saved-media previews unnecessarily accessing the network, incorrect default image selection, and stretching in some video previews.
- 修复悬浮球横屏贴边、已保存文件识别及大图预览异常。
  Fixed floating-overlay edge positioning in landscape, saved-file detection, and large-image preview issues.
- 修复大文件下载时存储不足提示、失败记录展示及备份恢复状态不准确的问题。
  Fixed insufficient-storage messages for large downloads, failed-record display, and inaccurate backup restore status.

### 已知问题 / Known issues

- 下载带 Live 图的小红书帖子时，动态部分可能被存成无法播放的 .mp4（实际是 HEIC 图片）；已在 1.10.1 修复。
  Posts with Live images downloaded from Xiaohongshu may save the dynamic portion as an unplayable .mp4 (it is actually a HEIC image); fixed in 1.10.1.

### 签名密钥变更 / Signing key change

- 本版本更换了签名密钥。从旧版本升级，需要先导出备份、卸载旧版、安装新版后恢复备份，再重新授权和登录。
  This release uses a new signing key. Upgrading from an older version requires exporting a backup, uninstalling the old version, installing the new version, restoring the backup, then re-authorizing and logging in.

## [1.9.0]

### 新增 / Added

- 支持 TikTok 视频和图集的解析、下载、预览及历史记录。
  Added parsing, downloading, previews, and history for TikTok videos and photo posts.
- 增加帖子 AI 标注识别、展示，并将标注写入媒体来源信息。
  Added recognition and display of post AI labels, including preservation in media provenance information.
- 增加 C2PA 媒体的安全保存与来源边车文件处理。
  Added safe saving of C2PA media with provenance sidecar files.

### 修改 / Changed

- 统一媒体文件命名并改进相册重建、来源信息回填和下载冲突处理。
  Standardized media filenames and improved gallery-based history rebuilding, provenance backfilling, and download conflict handling.
- 改进历史缩略图加载、下载任务状态反馈及媒体预览体验。
  Improved history thumbnail loading, download status feedback, and media previews.

### 修复 / Fixed

- 修复 TikTok 移动页面解析、短链识别及会话视频下载问题。
  Fixed TikTok mobile-page parsing, short-link recognition, and session-authenticated video downloads.
- 修复历史删除与下载并发、重复保存及相册文件重新定位问题。
  Fixed conflicts between history deletion and active downloads, duplicate saves, and gallery file relocation.
- 修复 Live Photo、媒体来源信息和多入口下载中的若干兼容问题。
  Fixed compatibility issues affecting Live Photos, media provenance information, and downloads from different entry points.

## [1.8.3]

### 新增 / Added

- 悬浮球选择面板支持长按预览大图和视频，并提供预览常驻、滑动切换及播放控制。
  Added long-press image and video previews to the floating selection panel, with persistent previews, swipe navigation, and playback controls.
- 支持直接输入媒体编号批量选择，缩略图默认关闭并可按需加载。
  Added batch selection by typing media numbers, with thumbnails disabled by default and loaded on demand.
- 增加下载队列页面，支持逐项取消、重试和批量删除，并在历史及预览页显示下载进度。
  Added a download queue with per-item cancellation, retries, and batch deletion, plus download progress in history and previews.

### 修改 / Changed

- 备份恢复遇到未完成下载时，可选择前往下载队列或取消全部后继续。
  Backup restoration now offers to open the download queue or cancel all unfinished downloads and continue.

### 修复 / Fixed

- 修复单项入队失败拖住其他下载及下载或相册导入长期停滞的问题。
  Fixed individual enqueue failures blocking other downloads and prolonged stalls during downloading or gallery import.
- 修复历史浏览器默认误选媒体的问题。
  Fixed incorrect default media selection in the history viewer.
- 改进 Instagram 敏感内容、年龄限制及动态加载帖子的解析，减少错误的登录失效提示。
  Improved parsing of sensitive, age-restricted, and dynamically loaded Instagram posts to reduce incorrect session-expired messages.

## [1.8.2]

### 新增 / Added

- 支持 MP4 和 MOV 视频的来源信息保存、读取与旧文件补写。
  Added provenance writing and reading for MP4 and MOV videos, including backfilling existing files.
- 支持 Live Photo 图片与视频配对，并在相册重建时合并为同一项。
  Added pairing of Live Photo images and videos into a single item when rebuilding history from the gallery.

### 修复 / Fixed

- 修复历史中已拆开的 Live Photo 记录无法正确合并的问题。
  Fixed previously split Live Photo history records not merging correctly.

## [1.8.1]

### 修改 / Changed

- 统一图片来源信息的读写规则，改善旧文件补写及 PNG 相册重建兼容性。
  Unified image provenance reading and writing rules to improve backfilling and gallery-based history rebuilding for PNG files.

### 修复 / Fixed

- 修复备份轮转与去重行为，保留最近七份备份且不影响同文件夹内的其他文件。
  Fixed backup rotation and deduplication to retain the latest seven backups without affecting other files in the same folder.

## [1.8.0]

### 新增 / Added

- 增加本地与用户指定文件夹的自动备份、备份预览及历史恢复功能。
  Added automatic backups to local storage and a user-selected folder, backup previews, and history restoration.
- 增加从相册重建历史、跨设备定位媒体文件和恢复设置的支持。
  Added gallery-based history rebuilding, media file relocation across devices, and settings restoration.

### 修改 / Changed

- 备份恢复支持合并历史与相册信息，并在恢复后重新定位本机文件。
  Backup restoration now merges history and gallery information and relocates local files after restoration.

### 修复 / Fixed

- 修复空历史自动备份覆盖现有备份、软删除记录被导出及重复恢复等问题。
  Fixed empty-history automatic backups overwriting existing backups, export of soft-deleted records, and duplicate restoration issues.
- 修复恢复时悬浮球权限、相册路径和历史文件匹配方面的问题。
  Fixed floating-overlay permission handling, album paths, and history file matching during restoration.

## [1.7.0] - 2026-10-22

- 新增 JPEG、PNG 和 WebP 图片来源元数据的写入与保留。
  Added provenance metadata writing and preservation for JPEG, PNG, and WebP images.
- 新增 C2PA 检测与安全跳过行为，不生成边车文件。
  Added C2PA detection and safe skip behavior without generating sidecars.
- 新增链接规范化、从相册重建历史、取消操作、相册选择及旧文件补写流程。
  Added URL normalization, gallery history rebuild, cancellation support, album selection, and legacy backfill flows.
- 完成单元与规范一致性测试覆盖，并完成小红书、Instagram 和 X 的 JPEG 下载真机验证。
  Completed unit/conformance coverage and device verification for JPEG downloads from Xiaohongshu, Instagram, and X.
- 记录已知限制及 AI 元数据验证流程。
  Documented known limitations and the AI metadata verification procedure.
