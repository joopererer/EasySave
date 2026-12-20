# EasySave Roadmap

> 版本完成后勾选对应项：把 `- [ ]` 改为 `- [x]`。
> 每次只实现指令中指定的版本功能，不要提前实现后续版本。

## 当前版本

- App：**v1.17.0**（versionCode 178）。
- 内置 parser：**1.4.17**（manifestVersion 14）。
- versionCode 规则：正式 App 的下一个 versionCode 须 ≥ 179。

## v1.17（已完成）

- [x] 已保存搜索覆盖标题、作者、正文、话题和文件名，命中词高亮，摘要对齐首个正文或话题命中位置。
- [x] 帖子标签支持批量编辑、标签管理、同步到 Google Drive 和恢复预览统计。下载时可选标签，原生面板也支持选择已有标签。
- [x] 统一操作配色，修复悬浮球进度收尾显示，重下本机已有内容前先确认。
- [x] 实况照片按静态图和视频成对恢复，加强释放空间时的整组保护。云端看图不再请求来源平台的视频。
- [x] 改进高清预览缓存复用与损坏恢复，修复看图页占位图裁切和比例变化。
- [x] 加强日志脱敏，按测试文件隔离数据库，清理测试临时文件。

## v1.18

- [ ] [在线播放视频与实况](tasks/v1.18-cloud-playback-plan.md)。James 已确定移动网络下逐次确认，磁盘缓存上限为 128 MiB，实况声音行为与本机一致。
- [ ] 自动释放规则。实现前先调研 Android 删除权限。
- [ ] 原生选择面板内直接新建标签：分享入口（Activity 窗口）和悬浮球入口（悬浮窗，需要处理焦点和输入法）分别评估。
- [ ] 其余技术债，包括启动缩略图排队超时、测试稳定性和缓存完整性巡检。

## v1.16（已完成）

- [x] 释放手机空间核心引擎：`history_db` 升级至 v10（新增 `free_space_journal` 与 `freed_at`）、实时 Drive 校验 + 流式 MD5 比对 + Live 图整组原子性、200 URI 分批系统删除、发现云端缺失立即重新入队、以及对账/自动备份防误判基建。
- [x] 本地离线小缩略图（`FreedThumbStore`，300MB 两级 LRU，不受「清除缓存」影响）与查看器「仅在云端」胶囊（2 秒自动收起、原图在线查看与下载复用、格式与大小即显、防按钮闪烁）。
- [x] 正式入口与批量页面：已保存页长按直接进多选 +「更多」菜单（下载到本机 / 重下 / 找回）、固定多选操作栏与部分适用说明、查看器「释放此文件」、以及「我的 → 云备份 → 释放空间」批量管理页面（组合筛选 `FreeSpaceFilterCriteria`、排序、全选/取消、后台扫描）。
- [x] 修复离线重启后旧下载批次覆盖 `cloudOnly` 状态、`recoverFreedFiles` 媒体 ID 匹配、版本号显示延迟与 4 个对负载敏感的测试。

## v1.16.1（已完成）

- [x] 多选操作栏方案实验：开发者选项中提供 A/B/C/D 四种新方案切换体验（默认方案 C 宫格面板），均保留适用帖子数角标和部分适用说明，纯图标时长按显示文字提示；v1.16.0 的「现行」操作栏作为 legacy 兼容层保留。
- [x] 进入或退出多选时列表不再跳动。
- [x] "已保存"页和云备份页的上传、下载队列图标使用与操作一致的颜色。

## 下一步计划（多选操作栏定案与清理）

- [ ] 确定多选操作栏最终方案后：删除落选方案代码、开发者选项中的「多选操作栏方案」切换入口和"现行"（legacy）兼容层，并处理 4 个固定为 legacy 的现有测试（`build137_history_ui_test.dart`、`build138_long_press_menu_test.dart`×2、`v115_p2_0a_test.dart`）。

## v1.15（已完成）

- [x] 从 Google Drive 恢复：云端目录增量同步与本地缓存、`CloudRestorePage`、按需/批量恢复到本机相册（走 `TransferService` 统一传输队列，支持断点续传）及平台子目录归档（`EasySave/<platform>/`）。
- [x] 「仅在云端」筛选与「显示已删除」开关：区分本地缺失与云端可恢复状态，云端有备份直接恢复，双端缺失引导重新解析预览。
- [x] 云端缩略图：Drive 云端缩略图加载、视频取帧与失败冷却缓存。
- [x] 高清预览与保存复用：大图后台加载保存同款高清候选（200ms 淡入、保持缩放平移、邻页预取与滑动取消），无全局索引并发安全的 `PreviewHdCache`（~300MB LRU / 24h TTL）跨主界面与悬浮球共享，命中后经原生传输引擎复用本地文件落盘（完整 XMP、历史确认与 Drive 自动备份）。
- [x] 分享「选择下载」优化：改用 `TYPE_APPLICATION` 关联共享 Activity，修复悬浮选择面板闪退/无响应问题。
- [x] 快速滚动条与已保存页优化：放大抓取热区与系统手势排除、1:1 跟随拖动、1.5 秒后收起并隐藏标签；离线冷启动延迟重操作、拖动占位框、回到顶部缩略图优先队列、图标化工具栏与创作者 2×2 封面修复。
- [x] 修复 `_unreadableIds` 导致的视频「不在本机」误判、统一剪贴板去重、修复部分 Live 图配对与重新下载路径。

## v1.11

### 第一批（本次）

- [x] 创作者模式排序：帖子数 / 最近保存时间 / 名称，各支持升序与降序，
      默认「最近保存」降序，选择持久化；只在创作者模式显示；纯内存排序。
- [x] 帖子模式瀑布流平衡布局：每个卡片放入当前较矮的一列，两列高度差
      ≤ 8dp 视为打平（打平放左列）；分组结束时若右列更长则整组左右对调，
      保证左列不短于右列；同样的数据每次布局一致。
- [x] 备份恢复时恢复自动备份设置：备份写入开关状态与文件夹显示名（不写 URI
      授权本身）；恢复时若备份里为开启，提示「是否继续自动备份到“<文件夹名>”？」，
      确认后打开系统文件夹选择器（尽量用 `EXTRA_INITIAL_URI` 定位原目录），
      授权成功才开启，取消则保持关闭；旧备份文件照常恢复、不弹提示。
- [x] 下载批次失败时自动保留日志快照：批次开始前 N=200 行到结束后 M=50 行，
      存私有目录，最多保留最近 10 份；「我的 → 日志」可查看与导出，导出走既有
      脱敏规则；不改变下载行为本身。
- [x] 缩略图超时诊断（只加日志，不改加载行为）：`local_decode_failed` 增加缩略图
      key、排队时长与执行时长（区分排队超时 / 系统调用超时）、在途原生请求数；
      本机缩略图结果按 10 秒时间窗汇总一行。

### 第二批：浏览页闭环

- [x] 缺失文件显示「不在本机」，保留缺失记录不删除。
- [x] 「重新下载这张 / 重新下载缺失的 N 张」预选缺失项。
- [x] 计数显示原始位置 / 原始总数（如 `3/8`）。
- [x] 帖子内单张删除。

### 第三批：浏览体验

- [x] 切换帖子 / 全部 / 创作者模式时保持各模式可见范围状态，并统一缩略图尺寸档位。
- [x] 大图低清占位拉伸全屏后交叉淡入高清。
- [x] 「图片格式」设置：兼容优先（默认）/ 原始格式 / JPEG。

## parser 1.4.17

> 已通过真机验证（验证包 versionCode 61），已由 merge commit 并入 `master` 并打
> annotated tag `parser-v1.4.17`（manifestVersion 14，bundle sha256
> `f49a8928…`）。验证报告见
> [`docs/tasks/parser-1.4.17-evidence.md`](tasks/parser-1.4.17-evidence.md)。

- [ ] 「已登录但会话失效」改为引导重新登录（当前归为 `PRIVATE_OR_UNAVAILABLE`）。
- [ ] 解析器直接生成 `imageView2/format/jpg/q/100` 全质量 jpg 候选，App 侧派生
      候选同时下线，避免重复候选。详见
      [`docs/tasks/parser-1.4.17-proposal.md`](tasks/parser-1.4.17-proposal.md)。
- [x] 帖子链接被重定向到 `/explore`／`/login` 时按未登录／会话失效回答
      `LOGIN_REQUIRED`，不再让用户看到 `FormatException`；所有 hook 一律返回
      App 能识别的结构（判断不出时 `INVALID_PAGE`）。

## v1.12

- [x] 后台引擎 `downloads-init` 4–8 秒的缩短（依据
      [`docs/tasks/build57-download-start-evidence.md`](tasks/build57-download-start-evidence.md) §6，
      任务拆分见 [`docs/tasks/v1.12.md`](tasks/v1.12.md)）：已结算的终态批次跳过
      `_afterTerminal`；`cancel-notification` 只在本次会话显示过通知时调用；
      `reconcile` 不阻塞入队。
- [x] 本地缩略图原生按缩小比例解码：独立线程池、可取消，替代 photo_manager 缩略图。
- [x] 缩略图超时回退网络封面并延迟重试（v1.11 第一批只加诊断日志，不改行为）。
- [x] 断点续传：`Range` + `If-Range`，用 ETag / Last-Modified 校验。
- [x] 内存缓存上限与落盘缩略图缓存。

## v1.12.1

- [x] 下载状态文案统一（卡片、队列、保存弹窗、悬浮球、通知一致化）。
- [x] 历史页 Live 标记对齐与启动单次修复。
- [x] 历史页「返回顶部」按钮（平滑滚动与长距离快速跳转）。
- [x] 历史页「新内容提示」与滚动回顶视觉高亮。

## v2.0

- [ ] 第一阶段：统一后台传输服务（下载与 Drive 上传共用）。
- [ ] 云同步：Google Drive 为主，后续支持自托管。

## v2.2

- [ ] 历史页新增「标签 / 分类目录」（合并需求；在云同步与基础架构稳定后开展）。

## 平台评估

- [ ] Pinterest 评估：排在 v2.0 第一阶段（统一后台传输服务）之后进行。先评估原生反混淆与 WebView 拦截两条技术路线的稳定性，不轻易采用混合模式。

## v1.13（排在 v2.0 之后）

- [ ] 实况合成为系统动态照片（可选，先小米 MicroVideo），依据公开格式规范独立实现。

## v1.11 之后的待办

### 参考来源与许可边界

- 思路参考：[NEORUAA/XHS_Downloader_Android](https://github.com/NEORUAA/XHS_Downloader_Android)
  （AGPL-3.0）。**只借鉴思路**（例如 CDN 的 `imageView2` 转码参数）：
  严禁阅读、复制或改写其源码；任何实现依据公开格式规范与自身实测独立完成。

### 待办

- [ ] F2（实况组角色判断、MD5 补救）待新日志复现后再定，168 起日志已包含帖子前缀、角色与原因。
- [x] 搜索摘要截断起点对齐：截取起点优先对齐到空格、标点或话题边界，避免从'[话题]#'中间开始（James 在 build 166 发现，build 171 完成）。

- [ ] 选择并添加开源许可证（由项目所有者决定；在此之前不添加 `LICENSE` 文件）。
- [ ] **XhsDomain 反复切换**：小红书解析时域名在 `xiaohongshu.com` 与 `rednote.com`
      之间来回选择（真机日志 `event=choose … reason=alias_valid` 连续 15–17 次，
      ParseWebView 导航 15–17 次、耗时 8.4–8.8s）。应给切换设上限，并在检测到
      未登录重定向（`/explore`、`/login`）时立即停止导航并直接报 `LOGIN_REQUIRED`。
      依据 [`docs/tasks/parser-1.4.17-evidence.md`](tasks/parser-1.4.17-evidence.md) §8。
- [ ] **App 不再显示原始异常文案**：界面曾出现
      `FormatException: Invalid parser hook result` + 「页面内容无法识别，可能已改版」
      （只有「重试」）。要求：`FormatException` 等原始异常一律折成可读文案；已知站点
      可能需要登录时提供「去登录」，不要只给「重试」。
- [ ] **TikTok `REGION_RESTRICTED`** 文案改为说明「该内容在当前地区不可用，登录无法解决」，
      避免用户尝试登录。
- [x] **技术债（173-2）** 清理 Flutter 测试临时目录、SQLite 文件及 Robolectric 重复解压留下的运行时文件（`561de5b`）。

- [ ] **技术债（174-4）** `SiteLinksCorpusTest` 依赖预先构建的 debug APK，清理构建输出后会失败。发布后改为使用测试夹具，不再依赖构建产物。

- [ ] **技术债（179）** OkHttp 5.5.1 的 AAR 元数据要求 compileSdk 37，项目当前为 36。`app/android/app/build.gradle.kts` 已关闭 AAR 元数据检查。后续对齐 AGP、compileSdk 和依赖要求，恢复检查并验证 debug 和 release 构建。

- [ ] **技术债（173-3）** 启动时缩略图批量 `queue_timeout`（每次约 80 个），v1.17 发布后处理。

- [ ] **技术债（173-3）** 对时间敏感的测试偶发失败，涉及 `p04c_transfer_and_parse_test.dart:635`（写死 20ms 等待）和 `build30_storage_full_download_test.dart` 的 tearDownAll（文件占用）。发布后统一改为等待条件满足，去掉固定等待时间。
      - [x] 多个测试文件共用 sqflite FFI 默认数据库，导致 `v116_p3_1_fix_test` 等偶发失败，已通过 `flutter_test_config.dart` 按文件隔离修复。

- [ ] **技术债（测试清理）** 每轮全量测试有一个测试的内存 SQLite 要等 8 秒超时才关闭（`[TEST_CLEANUP] type=sqlite`），找出是哪个测试留下了未完成的操作。

- [ ] **技术债（186）跨引擎删除与下载的顺序** 主界面和后台引擎仍依赖各自的时钟。长期考虑按帖子持久化删除代次，覆盖下载、恢复、重试和跨引擎迟到写入。
      - 全量测试 `history_delete_redownload_test.dart:188` 曾在删除 8 项后重新下载 3 项时读到 0 项。修复前 186 和 185（`b31593f`）独立对照各通过 10/10。原日志没有两个时间值，无法判定当次是否相等。代码确认相等会被 `deleted_at >= downloadStartedAt` 拦截，即使新批次在删除后才启动。
      - 186 使用每个 isolate 内严格递增的微秒值。Drive 恢复入队时保存微秒时间，旧任务沿用原生毫秒转微秒。保留删除屏障及相等时拒绝写入的规则。不同 isolate、进程重启和系统时间回拨仍可能造成跨引擎顺序误判。
      - 三种长期方案对比。改成严格大于最简单，但同刻旧批次会漏过。重新下载时清除屏障可恢复新记录，但更早的迟到写入也会通过。持久化删除代次能区分删除前后的任务，代价是需要变更存储和批次协议，并处理旧任务兼容。

- [ ] **技术债（172-3）** Flutter 全量测试耗时波动大（同一文件两轮相差 4 到 10 倍），`v111_batch3_scroll_position_test` 平均约 100 秒。
      - [x] Build 184 已修复 `v111_batch3_scroll_position_test.dart` 的 `a shrinking list lands at the top, never at the end`。Build 181 和 184 曾在原第 488 行报 `Expected: 2, Actual: 1`（`the records are gone`）。页面有 500 毫秒的合并刷新窗口，用例只固定等待约 320 毫秒（16 × 20 毫秒），且未推进模拟时间。数据库已读出两条，页面仍可能只显示一条。现先推进模拟时间越过窗口，在 5 秒上限内等待记录刷新和跨帧滚动恢复。保留记录数为 2、滚动位置为 0 的原断言，独立连续复测 20/20 通过。
      - [x] Build 184 已修复 `v111_build59_history_refresh_test.dart` 的两处等待。原第 403 行 `post-500` 在恢复前台后分组尚未出现，报 `Bad state: No element`。原第 447 行 `Post 777` 在数据库已读出 13 条时仍未渲染。历史结构刷新有 500 毫秒合并窗口，旧写法只固定等约 200 毫秒（10 × 20 毫秒），没有推进模拟时间，也不保证前台重读已完成。现推进 501 毫秒后按分组出现、消失或卡片出现等待，限时 5 秒。业务断言保持原样，断言后给相册同步留出异步执行机会再清理计时器。两例只使用本机图片，不触发视频时长回填。修改前 `post-500` 与上面的滚动用例在 184 和 183（`6085973`）分别独立对照，每例每版均通过 10/10。
      - [x] 上述 `post-500` 和 `Post 777` 修复后分别独立连续通过 20/20。
      - [ ] **已保存页测试等待** 统一跟踪[同类写法排查清单](tasks/v1.18-history-waits.md)。优先核对页面打开后写入的 6 个用例，再按实际加载条件检查首次加载用例。不要依靠固定帧数推断数据库或布局已就绪。

- [ ] **技术债（对负载敏感的测试）**：以下测试在高负载下（如 v1.16.0 发布门禁全量 `flutter test` 用时 7m39s）偶发超时，单独运行全部通过，后续需继续排查固定等待或共享状态：
      - [x] `v115_preview_hd_cache_test`（v1.16.1 改为事件/完成信号驱动，移除 3s 墙钟轮询）；
      - [x] `history_platform_alias_test`（已在 5bd54c2 修复）。
      - [ ] `drive_restore_p2_2b_test.dart` 的 `HistoryPage show-deleted works for both active post with deleted files and soft-deleted post`（v1.17 build 165 门禁发现）。历史记录尚未刷新到界面就执行断言，找不到 `Mixed Post`。
      - [ ] `history_pending_card_route_test.dart` 的 `waterfall history pending JobState.active card opens its four jobs`（v1.17 build 165 门禁发现）。固定等待窗口内记录刷新未完成，断言时找不到 `Selected pending post`。
      - [ ] `history_pending_card_route_test.dart` 的 `waterfall history pending JobState.failed card opens its four jobs`（v1.17 build 165 门禁发现）。固定等待窗口内记录刷新未完成，断言时找不到 `Selected pending post`。
      - [ ] `history_retry_recovery_test.dart` 的 `HistoryPage retry starts a fresh database read after timed-out open`（v1.17 build 165 门禁发现）。固定等待窗口不足，数据库在断言之后才重开成功，当时未显示空历史提示。
      - [ ] `p04a_transfer_pipeline_test.dart` 的 `candidate fallback re-enqueues next candidate on failure until exhausted`（v1.17 build 165 门禁发现）。固定等待窗口不足，第二个候选在断言后才入队，断言时只观察到 1 次入队，预期为 2 次。
      - [x] perf / screenshots 测试由环境变量控制，移除 `dart_test.yaml` 的 `exclude_tags`（`16857e7`）。
- [ ] **技术债（PreviewHdCache 后台完整性巡检）**：同长度损坏可能保留相同文件时间指纹。解码失败时已强制复验对应代。后续评估按上次验证时间分批校验 SHA-256，限制每轮文件数和读取字节数，避免影响前台命中和耗电。

- [ ] **技术债（`PreviewPoster` 封面请求失败与 build 164 `CdnImage`）**
      - build 147 的小红书与 Instagram CDN 出现 `REQUEST_FAILED HttpException`，候选原因包括 HTTP 状态、请求头（Referer/UA）、签名 URL 过期和并发限流。见 [v1.16 释放空间研究](tasks/v1.16-free-space-research.md)。
      - build 164 的 `StateError` 栈顶为 `CdnImage._fetchBytes → CdnImage._loadAsync → MultiFrameImageStreamCompleter._handleCodecReady`。`_fetchBytes` 在没有获准图片候选、或所有候选加载失败时抛出 `StateError('all image urls failed')`。单个候选失败记录为 `REQUEST_FAILED`，策略拒绝抛出 `MediaPolicyException`，解码失败走 `DECODE_FAILED`。栈摘要无法确认底层触发条件，当前没有请求取消、重复完成或流关闭的证据。
      - 两批日志经过同一封面加载链路。用 build 164 同一次加载的 `NO_COVER_DECLARED`、`REQUEST_FAILED`、`ALL_FAILED candidates=N` 和异常消息区分候选为空与候选耗尽，再判断是否与 build 147 同源。
      - 后续为无候选、候选耗尽和预期取消使用独立错误类型，保留最后一个候选异常和堆栈。用脱敏的候选数、失败阶段、HTTP 状态和耗时关联事件，覆盖无封面、全失败和取消的回归，再排查 CDN 请求原因。
- [ ] **技术债（`FreedThumbStore` 跨层查库）**：`FreedThumbStore` 目前在原生层直接只读查询
      `easysave_history.db` 判断哪些缩略图仍处于 `cloudOnly` 释放状态；以后可考虑改为由 Dart 层传入。

---

> 以下为历史版本与早期草案记录，保留原样。

## v1.1a 界面与本地能力

- [x] `ui-spec` 中的全部 UI 调整（见 `docs/design/ui-spec.md`）
  - 验收：首页/预览页/下载面板/历史页/"我的"页与 ui-spec §2 一致；无"原型版本"文字；深色模式下所有文字与背景对比度符合 Material 3 深色规范（无浅色残留）
- [x] 下载历史：本地数据库记录平台、作者、标题、缩略图、原帖链接、时间、文件数
  - 验收：断网可打开历史页；每条记录字段齐全；点击卡片可打开预览页
- [x] 设置页：相册名称（默认使用 App 名称）、文件名格式、同时保存文案为 txt、自动检测剪贴板开关、清除缓存、版本号
  - 验收：每项设置重启后保持；相册名称修改后新下载落到新相册；关闭自动检测后打开 App 不弹确认卡片
- [x] 复制文案：预览页可折叠文案区 + "复制文案"按钮（复制标题 + 正文）
  - 验收：复制文本为"标题换行正文"；无标题或无正文时不产生多余空行
- [x] 诊断信息：解析失败时可以复制平台、错误码、链接、App 版本；不能包含 cookie 或任何账号信息
  - 验收：复制文本含且仅含四项；全局搜索代码确认无 cookie 写入剪贴板/日志

## v1.1b 后台与重试

- [x] 后台下载 + 失败重试，用 `background_downloader` 包（通知栏按批次合并进度，切到后台时不中断；单个文件失败时 Manager 层换备用地址共试 3 次；仍失败的标红并可以单独重试；单个文件失败不导致整批报错）
  - 验收：下载中按 Home 键，通知栏进度持续更新；返回 App 进度无丢失；拔网 1 张后恢复，该张自动重试成功；3 次全失败时仅该行标红，其余文件正常落盘
  - 方案评估（实施前写进 PR 描述）：`background_downloader` 与现有 `gal` 直存链路的衔接方式（下载到沙盒再 `Gal.putImage/putVideo` 落盘，还是直接下载到相册目录）；通知栏 channel 与 App 名称；iOS 后台模式是否需要额外配置

## v1.1c 视频与 Live 预览

- [x] 视频和 Live 图全屏预览（`video_player` + 平台 Referer；真机未发现编解码问题，未引入 `media_kit`）
  - 先用 `video_player` 实现，通过 `VideoPlayerController.networkUrl` 的 `httpHeaders` 传入对应平台的 Referer；只有在真机上测出 `video_player` 无法满足的问题（例如编码不支持）时，才评估 `media_kit`，并说明原因和 APK 体积影响
  - 视频：全屏播放，带控制条；切到后台时暂停，离开页面时释放播放器
  - Live 图：默认显示静态图，长按播放 motion（静音、循环），松手停止
  - 验收：小红书视频、IG Reel、小红书 Live 图都能在预览页播放；连续切换 10 个视频后内存没有明显增长

## v1.2 分享与批量

- [x] 分享：把下载结果通过 Android 分享发给其他 App，附带原帖链接、作者、文案，用于和 UniPost 衔接
  - 验收：下载面板的 [分享] 可用；目标 App 收到图片和文本，链接、作者、文案齐全
- [x] 批量解析：一次粘贴多个链接，逐个解析并生成下载任务
  - 验收：粘贴包含 3 个帖子链接的文本，一次生成 3 个下载任务
- [x] YouTube 交给 Seal：识别到 YouTube 链接（youtube.com/watch、youtu.be、/shorts/）时不解析，提示"YouTube 视频由 Seal 下载"，通过 Android 分享 intent 把链接发给 Seal（包名 com.junkfood.seal）；没安装 Seal 时显示下载指引（F-Droid / GitHub Releases）
  - 验收：已装 Seal 时一键跳转并自动填好链接；没装时显示指引，不报错

## v1.3a 解析器统一

- [x] 把 extension/src 的 TS 解析器打包成一个可注入 WebView 的独立 JS（输入：页面数据；输出：spec 中的统一模型 JSON 或错误模型）
- [x] App 在页面加载完成后注入这个 JS 执行，用它的结果替换 Dart 解析器；保留 Dart 的统一模型和错误模型定义，删除 Dart 的平台解析器；fixture 测试只在 TS 端运行
  - 验收：小红书和 IG 的全部真机测试流程与 v1.1 结果一致；以后新增平台只需要写 TS 一份

## v1.3b 解析器云端热更新

- [x] 发布物：manifest.json（parserVersion、minAppVersion、sha256、Ed25519 签名、各平台启用开关和维护提示、各平台请求头/UA）+ parser.js
- [x] App：启动时检查更新，最多每 6 小时一次；下载后校验签名和哈希，缓存为"最近一个可用版本"；任何一步失败都回退到 App 内置版本；parserVersion 显示在"我的"页和诊断信息中
- [x] 安全：公钥内置在 App 中，签名验证失败时拒绝加载；严禁执行未签名的代码
- [x] 远程开关：平台被关闭时，解析该平台的链接显示维护提示，不发起请求
- [x] 发布流程：GitHub Actions 在推送 parser-v* tag 时运行全部 fixture 测试，通过后打包、签名，发布到 GitHub Releases；私钥只存放在 GitHub Secrets 中
- [x] 插件：遵守 Chrome MV3 规定，不加载远程代码，只拉取 manifest 中的平台开关和请求头配置
  - 验收：故意把一个解析规则改错，发布修复版 parser-v*，手机 App 不重装即可恢复正常；把签名改坏，App 拒绝加载并回退到内置版本

## v1.4 X (Twitter)

- [x] 只使用公开嵌入接口 cdn.syndication.twimg.com/tweet-result；需要登录的推文（敏感内容、锁定账号）返回 LOGIN_REQUIRED，不做 WebView 兜底
- [x] 请求方式参考 Vercel 的 react-tweet（MIT）中 token 的计算方法，以及 yt-dlp 的 Twitter 提取器
- [x] 图片取原图（name=orig），视频取码率最高的 mp4，GIF 作为无声 mp4 视频提取，引用推文只下载被分享推文自身的媒体
- [x] 接口 URL 模板、token 算法参数和请求头纳入 manifest.json 云端热更新配置
- [x] 先采集 fixture（单图、多图、视频、GIF、引用推文、已删除），再写 spec，再实现；按 v1.3 架构只写 TS 一份，支持热更新
  - 验收：全部 X fixture 测试通过；真机上从 X App 分享链接能下载

## v1.5 图库体验

- [x] 本地文件定位：引入 `photo_manager`，按"相册名 + 文件名"在系统相册中定位已保存的文件；历史记录保存每个文件的文件名和保存时间，定位成功后缓存媒体 ID；找不到的文件（用户已在相册中删除）显示"已从相册删除"占位，并提供"重新下载"
    - 验收：下载落盘时持久化相对文件名与保存时间戳；历史页/全屏浏览启动时通过 `photo_manager` 快速定位系统相册文件并缓存媒体 ID；相册手动删除文件后回到 App，该项显示"已从相册删除"占位及[重新下载]按钮，点击可重新下载恢复本地文件并刷新缓存
- [x] 本地缩略图：历史页和解析页"最近"的缩略图全部读取本地文件，不再使用 CDN 地址（CDN 地址带签名，会过期导致裂图）
  - 验收：历史页（瀑布流/列表/全部/创作者）及解析页"最近"缩略图全部优先从本地相册读取；断网冷启动 App，历史卡片与"最近"缩略图均能正常渲染，无任何 CDN 签名过期导致的裂图
- [x] 历史记录操作：点击卡片或列表行 → 打开本地文件的全屏浏览器；"重新解析"→ 重新解析原帖后进入预览页；"打开原帖"→ 用外部浏览器或对应 App 打开
  - 验收：点击卡片或列表行直接调起本地全屏浏览器；点击"重新解析"携带原帖链接发起解析并自动进入预览页；点击"打开原帖"调起系统外部应用或浏览器打开原帖链接
- [x] 统一的全屏浏览器组件：预览页（远程媒体）和历史页（本地文件）共用组件；左右滑动切换，顶部显示"当前 / 总数"；右上角圆形勾选框，选择状态与预览页同步；底部缩略图条可快速跳转，已选中有标记；双指缩放；视频直接播放，Live 图长按播放；下滑关闭；从网格进入时使用 Hero 过渡动画；底部操作提供重新解析、打开原帖、分享
  - 验收：两处共用同一组件实现；手势左右滑动切换顺畅，缩略图条高亮当前项并标记已选项；双指缩放正常；视频切到该页自动直接播放；Live 图默认静态，长按播放实况动效，松手暂停；下滑手势带有阻尼感并触发平滑关闭退出；进出均有顺滑的 Hero 共享元素动画；底部三项操作均可正常响应
- [x] 历史页改版：
  - 三个视图切换：顶部切换"帖子 / 全部 / 创作者"；帖子视图支持瀑布流和列表两种布局，切换后记住用户选择；全部视图将所有帖子的媒体打散平铺成瀑布流；创作者视图按作者聚合，每个作者展示四宫格封面，点击后进入帖子视图并带上该作者筛选
  - 瀑布流卡片：封面保持原始比例；多图帖子右上角显示张数，底部带有轻微叠层阴影；视频显示 ▶ 和时长，Live 图和 GIF 显示角标；底部暗色渐变遮罩上展示平台标签和标题
  - 列表行：点击整行进入全屏浏览；右侧保留"重新解析"和"打开原帖"两个小图标按钮
  - 紧凑工具栏：只用小图标按钮（约 34px，图标 18px），从左到右为搜索、平台筛选、排序、布局切换（布局切换仅在帖子视图显示）；点击后弹出小菜单；有生效中的条件时图标高亮
  - 搜索与排序：搜索展开输入框，按标题和作者过滤；排序支持最新保存、最早保存（按日期分组吸顶）、按类型（图片/视频/Live 图/GIF 分组带数量）、文件最多、按作者（后两者不分组）
  - 筛选与空状态：生效中的平台或作者筛选以可点击清除的小标签显示在视图切换栏右侧；搜索或筛选无结果时显示空状态提示和"清除筛选"按钮
  - 验收：三视图切换平滑；瀑布流/列表布局切换后偏好持久化保存，重启有效；创作者四宫格点击正确跳转并筛选；卡片比例、多图叠层阴影与角标符合规范；工具栏高亮与小菜单交互无误；各排序模式分组与吸顶正确；筛选小标签支持一键清除；空状态支持一键重置筛选
- [x] 历史页的删除与多选：
  - 列表左滑显示删除按钮；瀑布流和"全部"视图不支持左滑以防手势冲突
  - 长按卡片或行进入多选模式：顶部显示"已选 N 项"和全选，底部导航替换为"分享 / 删除"；"全部"视图按单个文件多选，只提供分享
  - 删除确认面板：默认只删除记录，删除后底部提示条支持撤销；可勾选"同时删除相册中的 N 个文件"（默认不勾选），勾选后不支持撤销，通过 `MediaStore.createDeleteRequest` 走系统确认；用户在系统确认中拒绝时，只删除记录并提示
  - 验收：仅列表视图支持左滑露出删除；长按进入多选，顶栏与底栏状态替换完整；"全部"视图多选底栏仅有分享；删除确认面板默认不勾选删文件，点击确认后记录移出并显示 SnackBar [撤销]；勾选删除文件时明确提示不可撤销并调起系统确认，系统授权同意则文件与记录双删，用户拒绝时仅删除记录并 Toast 提示相册文件已保留
- [x] GIF 支持：统一模型中区分 GIF 和普通视频（新增 `gif` 类型，或给视频加 `isGif` 标记，两端解析器和 spec 同步修改）；GIF 自动播放、无限循环、静音、不显示进度条，点击暂停/继续；卡片和缩略图显示 GIF 角标；存到相册时仍保存为 mp4
  - 验收：spec 和 TS/Dart 统一模型已同步支持 GIF；两端解析器能准确输出 GIF 标记；预览页与全屏中 GIF 自动无限循环播放、静音、不显进度条，点击可暂停/继续，左上角显示 GIF 角标；相册落盘为 mp4 且可正常查看播放
- [x] 解析页"最近"改版：保持现有列表样式，只把缩略图改为本地文件，点击进入全屏浏览器，不加左滑和长按
  - 验收：解析首页"最近"维持 3 行紧凑卡片样式；缩略图改为加载本地相册文件；点击直接唤起本地全屏浏览器；无左滑与长按手势

## v1.6 快捷入口

> 交互细节以 [`docs/design/bubble-prototype/`](file:///d:/workspace/IdeaProjects/EasySave/docs/design/bubble-prototype/) 中的截图为准。悬浮球、前台服务用**原生 Kotlin** 实现；解析与下载在**后台 Flutter 引擎**中运行，复用现有 TS 解析器与 `DownloadManager`，不写第二套。

- [x] 分享到 EasySave 后台下载：在系统分享面板选择"EasySave 后台下载"（与打开 App 的分享入口并存），透明 Activity 抽链接 → 从前台启动后台服务 → 立即返回原 App；无链接时提示"没有可解析的链接"
  - 验收：从 IG / X / 浏览器分享一条帖子链接并选"EasySave 后台下载"后，不进入 EasySave、原 App 保持在前台，通知栏出现下载进度，完成后写入相册与历史；分享不含链接的文字时提示"没有可解析的链接"；打开 App 的分享入口行为不变
- [x] 下拉菜单快捷开关（Quick Settings Tile）：label "EasySave 下载"，单色线条图标；点击后经透明页面读剪贴板并直接执行"全部下载"；下载中磁贴显示激活态与进度（Android 10+），空闲恢复；「我的 → 设置 → 快捷入口」提供"添加到控制中心"（Android 13+ 调 `StatusBarManager.requestAddTileService`，Android 12- 显示图文说明）
  - 验收：MIUI 控制中心能编辑并添加"EasySave 下载"磁贴；点击后下拉面板收起并对剪贴板中的链接执行"全部下载"（不打开 App 界面）；在小红书复制链接后走通一次完整下载；下载中磁贴显示进度、空闲时恢复；"添加到控制中心"在 13+ 弹系统确认框、12- 显示说明
- [x] 悬浮球（可选功能，默认关闭，在"我的 → 设置"中开启；开启时引导用户授予"显示在其他应用上层"权限）
  - [x] 权限撤销处理：用户在系统设置里撤销"显示在其他应用上层"权限后，悬浮球自动关闭、设置里的开关同步变为关闭，下次开启时重新引导授权
  - [x] 外观：渐变色圆形按钮（复用主渐变 `#FC494C → #FA662E`），可拖动，松手后吸附到最近的左/右屏幕边缘；闲置时略微透明（如 80% 不透明度）。**不做"剪贴板有链接就显示绿点/晃动"**——Android 10+ 后台拿不到剪贴板变化回调（真机验证），改为**仅点击时读取剪贴板**
  - [x] 点击：读取剪贴板（通过短暂打开一个透明页面读取，读取后立即关闭）；**必须在透明页面获得窗口焦点后再读**（真机在 MIUI 上 `onCreate` 直接读会返回空）；没有支持的链接时提示"先在 App 里复制链接"；有链接时向屏幕内侧展开圆形菜单，带半透明遮罩，点击空白处收起
  - [x] 菜单四项：**全部下载** / **选择下载** / **复制文案** / **打开 EasySave**
    - 全部下载：后台解析并下载，不打开 App 界面；悬浮球显示"已完成 / 总数"与进度环，通知栏同步进度；完成后悬浮球显示 ✓ 并提示保存到哪个相册；点击通知进入历史页
    - 选择下载：**原生 View 面板**（`SelectPanelView`）以 `TYPE_APPLICATION_OVERLAY` 悬浮窗显示（半透明蒙层 + 底部圆角卡片 + 三列缩略图网格，可勾选、带全选/取消全选、加载时 shimmer 呼吸占位、已下载过的图打「已存」角标），确认后转入后台下载，流程同"全部下载"；**不新建第三个引擎**（真机验证：FlutterView 挂 overlay 在 MIUI 上不可靠，故改为原生）
    - 复制文案：后台解析后把标题和正文写入剪贴板，完成后提示
    - 打开 EasySave：唯一启动完整 App 的选项，直接进入该帖子的预览页
  - [x] 下载进行中点击悬浮球：提示当前进度，不重复发起
  - [x] 拖到屏幕底部的关闭区域：关闭悬浮球，并提示可在设置中重新开启
  - [x] 解析失败（需要登录、链接失效等）：悬浮球显示错误状态，点击后打开 App 的对应错误页
  - [x] 所有下载都写入历史记录，和在 App 内下载完全一致
  - 验收：开启悬浮球后授予"显示在其他应用上层"权限，悬浮球出现在其它 App 之上并能拖动、松手吸附到最近边缘、闲置半透明；点击悬浮球且剪贴板无有效链接时提示"先在 App 里复制链接"，有链接时向内侧展开四项圆形菜单、点空白处收起；"全部下载"不进 App 即完成后台下载，悬浮球显示"n/N"进度环、通知栏进度同步、完成后显示 ✓ 与相册名、点通知进历史页；"选择下载"由原生 View 面板（SelectPanelView）以 TYPE_APPLICATION_OVERLAY 悬浮窗显示、三列缩略图网格、可勾选与全选、确认后转入后台下载；"复制文案"完成后剪贴板含标题+正文；"打开 EasySave"进入该帖预览页；下载中再点悬浮球只提示进度不重复发起；拖到底部关闭区域可关闭并提示；撤销"显示在其他应用上层"权限后悬浮球消失、设置开关自动关闭、再次开启重新引导授权；解析失败时悬浮球呈错误态、点击进入对应错误页；以上产生的记录在历史页可见且与 App 内下载一致
- [x] 技术要求：悬浮球与前台服务用原生 Kotlin 实现；解析和下载在后台 Flutter 引擎中运行（复用现有解析器与 `DownloadManager`，不写第二套）；Android 14 及以上声明前台服务类型
  - [x] 批次归属与并发：主界面引擎与后台引擎共用 `DownloadManager` / `HistoryDb`，每个下载批次必须**标记来源**（main / background），**每个引擎只处理自己发起的批次**（含"启动时补存"的恢复逻辑），避免重复保存到相册与重复写历史；SQLite 并发写入通过单一连接 + 串行化（WAL 模式）处理
    - 已实现（`docs/tasks/v1.6.md` §4.8.1）：批次带 `source` 且 `batchId` 带来源前缀；他源批次默认跳过、非本引擎的更新忽略；发起方每 15s 刷新快照，另一引擎仅在「快照超 90s 未刷新 + 任务全部终态」时认领；相册导入前按文件名精确查重跳过重复落盘；历史 upsert 事务化；SQLite 开 WAL + busy_timeout=5000
    - **真机验证通过**（`docs/tasks/v1.6.md` §5.5）：主引擎常驻时悬浮球下载只落盘一份；`adb logcat -s V16DL` 可核对归属与忽略日志
  - 验收：悬浮球与前台服务为原生实现；解析/下载复用 App 内同一套解析器与下载管理器（无第二套实现）；Android 14+ 正确声明 `foregroundServiceType` 并在通知栏展示常驻前台服务；后台引擎在 App 界面未打开时仍能完成解析与下载；后台引擎与主界面同时运行时，各自发起的批次互不重复写历史/重复落盘，App 重启后的"启动时补存"只由发起方引擎执行

## v1.7 来源元数据

- [x] 测试向量：直接引用 docs/provenance-spec/test-vectors/ 中的文件（相对路径读取，不复制）
- [x] 说明文档：spec/metadata.md 完整说明 EasySave 如何使用规范（写哪些字段、各平台字段来源、何时写入），不重复规范内容
- [x] 元数据写入：下载完成、存入相册前，用**纯 Dart 字节操作**向 JPEG/PNG/WebP 写入 XMP；只改元数据段，不重新编码；写入失败不影响保存，只记日志。视频本版本不写
- [x] 保留已有字段：读出已有 XMP，只改规范涉及的字段，其他字段原样保留；已有 assetId 时不覆盖
- [x] C2PA 检测：JPEG 为 APP11 JUMBF 含 "c2pa"、PNG 为 caBX 块、WebP 为 RIFF "C2PA" 块；检测到时不嵌入，跳过并记日志；本版本不生成边车文件
- [x] 链接规范化：在 Dart 侧实现，通过 urls.json 全部用例
- [x] 设置项："在图片中保存来源信息"（默认开启）；assetId 同时存入 HistoryDb files_json 以便重新下载时复用
- [x] 从相册重建历史：「我的 → 设置 → 从相册重建历史」入口；扫描 EasySave 相册读取元数据，按 platform+sourceId 分组、按 itemIndex 排序重建 HistoryDb，已有记录合并而不是重复插入
- [x] 为旧文件补写来源信息：「我的 → 设置 → 为旧文件补写来源信息」入口；对历史中已关联相册文件、且 App 仍有写权限的文件批量补写，没有权限的用 `MediaStore.createWriteRequest` 批量请求授权（与删除流程一致），用户拒绝的才跳过并计数
- [x] 测试：通过 SPEC 第 10 节一致性要求（读取用例、往返、保留外来字段、assetId 不变、像素不变、链接规范化）；各格式 C2PA 检测验证
- [x] AI 元数据验证：按 spec/metadata.md §8.4 完成小红书与 Instagram 样本验证（两平台分发原图均不含 AI 标识，仅页面数据含声明；写入 EasySave XMP 不涉及也不会破坏 AI 标识）；结果已写入报告
- [x] 完成报告：在 docs/tasks/v1.7.md 写报告（通过的测试用例、各格式实测支持情况、已知限制、对规范的修改建议）
  - 验收：通过全部测试用例；相册文件带完整来源元数据；Windows 资源管理器可读取标题/作者；设置项可控制写入；重建历史和补写功能正常；AI 元数据保留完整


## v1.7.1 悬浮球贴边半隐藏

- [x] 闲置时贴边半隐藏：松手吸附到边缘后等待 2.5 秒，用 200ms 动画滑入屏幕边缘，只露出一半，透明度降到 60%
- [x] 有状态时不隐藏：下载中（进度环）、完成 ✓、错误状态时完整显示；状态结束后回到闲置计时
- [x] 点击半隐藏的球直接执行点击行为（读剪贴板 + 展开菜单）并滑出完整显示；拖动时也先滑出
- [x] 触摸区域：隐藏状态下可点区域至少 44dp 宽（在屏幕边缘额外留透明触摸区），不能只有露出的那一半
- [x] 与系统返回手势的冲突防护：拖动设置移动阈值（小于约 10dp 滑动不算拖动）；默认位置屏幕中间偏上；上下边缘留出安全距离，避开状态栏、刘海和导航条
- [x] 设置项「闲置时贴边隐藏」：位于悬浮球设置分组，默认开启；关闭后保持贴边完整显示（80% 透明度）
  - 验收：闲置 2.5 秒后平滑半隐藏并降透明度；有状态时不隐藏；半隐藏状态下一键点击直接展开菜单并滑出；拖动有防误触阈值；设置开关切换有效

## v1.8 备份与恢复

- [x] 备份格式规范（`spec/backup.md` 定义）：单个 JSON 文件 `easysave-backup.json`
  - 顶层：format="easysave-backup"、formatVersion=1、exportedAt（带时区）、appVersion、provenanceSpecVersion（共用常量）、settings（仅非敏感设置项）、posts[]
  - 每个 post：platform、sourceId、originalUrl（保留用于重新解析）、title、authorName、caption、createdAt、files[]；files[] 包含 filename、relativePath（MediaStore RELATIVE_PATH）、savedAt、mediaType、mediaId、itemIndex、assetId 及按 provenance-spec 第 7 节 JSON 结构表示的 provenance
  - 绝不包含：cookie、Authorization、WebView 数据、登录状态、解析器缓存、日志；xsec_token 仅允许出现在原始链接中；单元测试对导出 JSON 全文检查不含敏感键
  - 遇到更高的 formatVersion：拒绝并提示升级 App，不崩溃
- [x] 导出与导入（纯 Dart，可单元测试）：
  - 导出：从 HistoryDb 生成一致性的 JSON（在一个读事务内完成）
  - 导入：按 (platform, sourceId) 合并帖子，按 assetId 合并文件；重复导入不产生重复记录；与已有记录冲突时，捕获字段以相册文件中的 XMP 为准
  - 从备份恢复为用户主动操作：写入历史时使用 restoreDeleted: true，备份中存在、当前被删除的记录恢复可见
  - 单元测试：导出→清空→导入后数据完全一致；导入两次结果不变；字段缺失的旧格式也能导入；已删除记录经恢复后可见；敏感词全文检测
- [x] 第 2 层：Android 自动备份：
  - App 在每批下载完成后（最多每小时一次）和每天首次启动时，把 JSON 写到私有目录 `files/backup/easysave-backup.json`
  - 配置 `dataExtractionRules`（Android 12+）和 `fullBackupContent`（Android 11 及以下）：只包含这一个文件，排除数据库、shared_prefs、app_webview、cache、解析器缓存、日志
  - 提供 `adb shell bmgr backupnow` 等测试方法，由真机验证
- [x] 第 3 层：自动备份到用户选择的文件夹：
  - 「我的 → 设置 → 备份与恢复」：选择文件夹（ACTION_OPEN_DOCUMENT_TREE，持久化 URI 权限），建议默认位置 `Documents/EasySave Backup`
  - 自动导出 `easysave-backup-YYYYMMDD-HHmm.json`，保留最近 7 份；"立即备份"按钮；显示上次备份时间
  - 文件夹权限失效（重装、用户撤销）时，提示重新选择，不静默失败；交互参考 Mihon 自动备份设计
- [x] 恢复流程与联动：
  - 「从备份恢复」：ACTION_OPEN_DOCUMENT 选择备份文件 → 显示预览（帖子数、文件数、备份时间）→ 确认后合并导入
  - 首次启动或历史为空时，提示：从备份文件恢复 / 从相册重建 / 跳过
  - 恢复完成后自动执行一次"从相册重建历史"，补上备份之后下载的文件，并重新定位相册文件
- [x] 设置项备份恢复：
  - 仅包含非敏感设置（相册名、用过的相册名列表、文件名格式、来源信息开关、悬浮球开关、闲置时贴边隐藏等）
  - 恢复悬浮球开关时不自动请求悬浮窗权限：若当前没有权限，开关恢复为关闭，并在恢复结果中提示"悬浮球需重新授权后开启"
  - 设置中的列表字段不得使用不可修改集合作为默认值
- [x] files_json 新增 relativePath 字段：
  - 新下载的文件保存后记录；旧记录在 GalleryLocatorService 定位成功时补写
  - 换手机恢复（mediaId 失效）时，先按 relativePath + 文件名查找，找不到再在用过的相册中按文件名查找
- [x] 验收：全部单元测试通过；真机测试验证完整流程（立即备份导出 → 成功预览 → 清除 App 数据 → 首次启动提示 → 从备份文件恢复 → 自动从相册重建，同时验证相册名默认列表修复）

## v1.9 TikTok

- [ ] 从页面的 \_\_UNIVERSAL_DATA_FOR_REHYDRATION\_\_ 取数据；视频用 playAddr（无水印），不用 downloadAddr（有水印）；同时支持图文帖子
- [ ] 下载时带上 WebView 的 cookie 和 Referer
- [ ] 参考 yt-dlp 的 TikTok 提取器
- [ ] 先采集 fixture（视频、图文），再写 spec，再实现；按 v1.3 架构只写 TS 一份，支持热更新
  - 验收：两种 fixture 测试通过；真机下载的视频没有水印

## v1.10 数据驱动解析：站点清单 + 通用下载能力（草案）

目标：新增或修复网站支持时，大多数情况下只需发布新的解析器和站点清单，不需要发布新版 App。解析仍在用户设备上进行，不引入解析服务器。

### 不做的事（原则）
- 不在服务器上执行解析，不向任何服务器发送用户的 Cookie 或账号信息。
- 服务器只做静态分发（GitHub Releases / Pages 等免费托管），不运行代码。

### 1. 站点清单（sites manifest）
与解析器一起签名发布，结构由 JSON Schema 定义：
- id、显示名、规范平台名（platform）、图标（可选，缺省时用通用图标）
- 链接识别：URL 匹配规则；需要展开的短链域名列表
- 加载方式：打开哪个规范化链接；是否需要登录、登录页地址、判断已登录的 Cookie 名
- 解析模块名
- minAppVersion：低于此版本的 App 忽略该站点
- 清单版本号（只增不减）

### 2. 通用下载能力（解析结果声明，App 统一执行）
解析结果中的每个媒体项可以声明下载要求：
- headers：只允许白名单内的请求头（Referer、Origin、User-Agent、Range），其他请求头一律拒绝；
- cookieDomains：需要附带哪些域名的 Cookie。App 只在媒体地址的主机名属于该域名时才附带，并且该域名必须在站点清单中为本站点声明过；
- 地址有效期（如有），过期后提示重新解析。
Cookie 只在内存中传递，不写入日志、诊断信息或备份。

### 3. 安全
- 清单和解析器都用现有的签名机制校验，App 内置公钥；私钥不进仓库，也不交给 Agent。
- 防回滚：版本号不得低于本地已有的版本。
- 下载失败或签名校验失败时，继续使用本地缓存或 App 内置的版本。
- 恶意清单测试：越权的请求头、不匹配的 Cookie 域名、过高的 minAppVersion、签名错误，都必须被拒绝。

### 4. App 改造
- 剪贴板识别、悬浮球、分享入口、解析入口都改为按清单匹配链接，删除写死的平台列表（Dart 和 Kotlin 两边都要改）。
- 平台显示名和图标优先取清单，内置的平台保留本地图标。
- 下载器按解析结果中声明的要求带请求头和 Cookie，不再为单个平台写专门代码。
- 清单检查频率：每天最多一次，使用 ETag，失败时静默跳过并记日志。

### 5. 规范
- 规范中写明平台名列表不是封闭的：新平台可以先用小写标识符，之后再在规范中登记。
- 抖音平台名：douyin。sourceId、authorId 和链接规范化规则先在规范中补充，再实现。

### 6. 用抖音验证
- 抖音只通过"新解析模块 + 清单条目"接入，App 代码只允许做通用改动。如果必须为抖音写专门代码，说明通用能力还有缺口，要先补上通用能力。
- 浏览器扩展可以复用同一套解析模块（可选，不在本版本范围内）。

### 7. 验收
- 用一个只更新了清单和解析器的新版本，在不重装 App 的情况下让 App 支持抖音链接（真机验证）。
- 小红书、IG、X、TikTok 迁移到清单方式后，原有的下载功能和测试全部通过。

## v1.11 EasySave 浏览（草案）

目标：收到任何受支持网站的链接时，不需要安装对应的 App，用 EasySave 就能查看内容，需要时再下载。

- [ ] 帖子详情多选删除单张或多张文件；依赖 v1.10 的 2c 备份 v2 文件行定义，完整要求见 `docs/tasks/v1.11.md`。

### 1. 入口
- 系统分享菜单新增一个入口"EasySave 浏览"（activity-alias，有独立的名称和图标），与现有的"EasySave"（保存）并列。
- App 内：粘贴链接后可以选"浏览"或"保存"；悬浮球识别到链接时增加"浏览"选项。
- 可选：为受支持网站的链接注册"打开方式"（不能作为默认打开方式，只会出现在系统的选择列表中）。

### 2. 返回行为
- 从其他 App 分享进来：浏览页在独立的任务中打开；按返回键关闭浏览页，回到来源 App；不显示 EasySave 主界面，也不影响 EasySave 原有的界面状态。
- 从 EasySave 内部打开：按返回键回到上一页。
- 冷启动时先显示加载状态，尽快显示内容。

### 3. 浏览页内容
- 用解析得到的统一数据展示内容，不渲染原网页（不会有"打开 App"弹窗和登录墙）。
- 媒体轮播：图片、视频、Live 图；作者、标题、正文、发布时间、平台标识；有 AI 标注时显示标签（来自 aiLabel）。
- 操作：下载全部或所选（复用现有的预览选择界面）、打开原链接、分享。
- 评论：不在本版本范围内。页面数据中有评论时，以后可以只读显示前几条。
- 视频播放：需要请求头或 Cookie 的视频，播放器按解析结果声明的要求带上；地址过期时自动重新解析。

### 4. 登录
- 需要登录的网站，显示"需要登录"和登录入口（复用现有的登录 WebView），并提示风险："在第三方 App 中登录可能触发平台的安全验证，建议使用小号"。

### 5. 记录与隐私
- 浏览不写入"已保存"。
- "最近浏览"默认关闭；开启后单独存储，最多保留 50 条，保存 7 天，不进入备份。
- 在浏览页点下载：走正常的保存流程，结果出现在"已保存"中。

### 6. 改名
- "历史"页改名为"已保存"（底部标签、标题、文案、文档）。

### 7. 不支持的链接
- 提示"暂不支持该网站"，提供"用浏览器打开"。不做通用网页浏览器。

### 8. 已知限制（写进说明）
- 微信视频号等只能在官方 App 内打开的内容不受支持。
- 只能查看，不能互动（点赞、评论、关注）。
- 去水印下载加替代浏览，在应用商店上架会有风险，目前以自行分发 APK 为主。

## v2.0 已保存 + Google Drive 同步（草案）

目标：让保存过的内容不再只依赖这一台手机——文件和记录都可以同步到用户自己的 Google Drive，换机后能找回。

范围：
1. Google Drive 同步（默认关闭，用户主动开启）：
   - 授权只申请 drive.file 范围（App 只能访问自己创建的文件，看不到用户网盘里的其他内容）。
   - 登录方式需兼容没有 Google 服务的手机（如国行 ROM），优先考虑浏览器 OAuth（AppAuth）方案，在实现前调研确认。
   - 上传原文件（保留 XMP 来源信息，不做重新编码）到 Drive 的"EasySave/"目录下。
   - 后台上传队列：可断点续传；可选"仅 Wi-Fi"；失败自动重试并在界面显示状态。
   - 按 assetId 去重，同一文件不重复上传。
   - 历史记录中为每个文件记录 Drive 文件 ID 和同步状态。
2. 备份 JSON 同步到 Drive 的"EasySave/backups/"，保留最近 7 份，作为第 4 种备份方式。用户能看到这些文件，换机时可直接从 Drive 选择恢复。
3. 换机恢复：从 Drive 备份恢复记录后，本机不存在的文件显示为"仅在云端"，可按需重新下载到相册。

暂不包括：
- OneDrive、百度网盘等其他网盘；
- 多设备实时双向同步；
- 资料管理功能（属于 File Organizer）。

待定问题：
- 在 App 中删除记录时，是否同时删除 Drive 上的文件（默认不删？给选项？）；
- 云端存储空间不足时的处理；
- Google OAuth 同意屏幕的审核要求（以 Google 当前政策为准）；
- "仅在云端"的文件是否显示缩略图（需额外请求 Drive 缩略图）。

前置条件：v1.11。

## v2

- [ ] Live 图保存为动态照片（Motion Photo）
  - 验收：相册中可播放动效；小米/OPPO/三星至少一台真机验证
- [ ] 平台改版维护脚本
  - 验收：`spec/fixtures` 新增改版后 HTML fixture 并通过；CHANGELOG 记录适配
- [ ] 插件功能与 App 对齐
  - 验收：同一 fixture，插件与 App 解析结果一致
- [ ] iOS 版本
  - 验收：TestFlight 可安装；保存到相册权限流程正常

## 后续想法

- [ ] 解析器读取平台页面数据中的 AI 标记（IG 的 AI info、小红书的"含 AI 生成内容"声明），写入 IPTC 标准字段 Iptc4xmpExt:DigitalSourceType（如 trainedAlgorithmicMedia）。两个平台都已确认页面上有此标记而文件中没有。需先采集带 AI 标记的 fixture，确认标记在页面数据中的字段位置，同步修改 spec/parsing.md 与统一模型，并向 provenance-spec 提出规范修改建议。
- [ ] 真机自动化测试脚本待完善（`tools/device_test/` 当前脚本保留，不删除）
- [ ] 文字选择菜单（PROCESS_TEXT）：在任何 App 里选中包含链接的文字，系统浮动菜单出现"EasySave 下载"→ 后台下载。**v1.6 不做**（用户很少能直接选中完整链接，实用性低；系统分享面板才是 IG/X/浏览器的主要路径，v1.6 已改为"分享到 EasySave 后台下载"）。此处仅作记录，后续视需要再评估。
  - 备注：部分 MIUI 系统 App（如自带记事本）与微信输入框不显示第三方 PROCESS_TEXT 菜单。

## 明确不支持

- **微信视频号**：视频加密，只能在 PC 端通过代理实现，不符合本项目架构，**不要尝试实现**。
- **YouTube**：EasySave 不内置下载，统一交给 Seal 处理（见 v1.2）。原因：需要 JS 运行时和 PO Token，Seal 在 Android 上 2026 年仍频繁出现 403 和机器人验证；内置 yt-dlp 会让 APK 增加数十 MB；违反 YouTube 条款和应用商店政策。**不要尝试内置 yt-dlp 或 youtubedl-android**。

## 技术债（v1.15 收尾汇总）

- [ ] **Android 单元测试数据库 CloseGuard 警告（172-1a）**。核对 `DriveUploadChannels.maybeAutoEnqueueFromAck`、`clearPostsLocalDeleted` 与 `DriveUploadStore` 的连接归属，以及 `TransferChannelContractTest` 初始化的共享调度器、独立 `TransferStore` 和 `TransferFinalizerTest` 的数据库收尾。警告出现在 `DriveCatalogSyncTest`、`DriveThumbnailEncodingTest`、`TransferFinalizerTest`、`TransferSchedulerTest` 的 XML 中，垃圾回收时所在的测试可能与打开连接的测试不同。按分配堆栈逐项排查，复跑全量测试确认。

- [ ] **缩略图加载与相册重操作解耦、排队与解码超时分离**（build 146 记录）
  - **诊断结论**：已保存页的缩略图解码（AssetEntityImageProvider）、单条资产查询（getAssetByIdAsync）、相册刷新（refresh-media / preloadMediaIds）、相册扫描（refresh-scan / scanAlbum）、queryFixedMedia、HistoryRebuildService 与 Saver 均共用 photo_manager 插件的同一个原生线程池。build 145 日志中 ThumbStat 出现长期 ok=0、inflight=83–85 不降且伴随 refresh-media-failed ms=5005 / refresh-scan-failed ms=5002，原因是 _startWatchdogAdmitted() 在入队时即计入 inflight，而 _armWatchdogTimer() 在 build 143 改为拿到队列槽位进入 _attachProviderStream() 才启动；当原生线程池被重操作阻塞时，队列中等待的 ~80 个请求从未启动超时计时器，导致 inflight 永久挂起。
  - **ContentResolver.loadThumbnail() 替代方案评估（未实现，供后续立项参考）**：Android 10+ 改用 ContentResolver.loadThumbnail(uri, Size, CancellationSignal)（Android 9 及以下回退 MediaStore.Images/Video.Thumbnails），配合自建支持优先级与取消的线程池及应用私有磁盘缩略图缓存。
    - 涉及改动文件：原生侧 NativeChannels.kt、NativeThumbBitmaps.kt / NativeLocalBitmap.kt、ThumbnailQueues.kt；Dart 侧 VerifiedAssetImage（自定义 ImageProvider 替代 AssetEntityImageProvider）、LocalThumbnailQueue。
    - 三项主要风险：1）快速滑出视口取消 CancellationSignal 与写盘缓存的竞态（必须先写临时文件再原子重命名，防止半截损坏）；2）mediaId 到图片/视频 ContentUri 的映射、视频首帧与 EXIF 旋转一致性，以及部分厂商 ROM 系统媒体服务 IPC 限流（并发度仍需控制在 4–6）；3）与 PreviewHdCache、SharedPreviewCache 叠加后的磁盘总预算与 LRU 淘汰协调。
  - **待办（超时拆分）**：build 146 为防止 inflight 永久卡住，已暂时将 5 秒看门狗改回在 _startWatchdogAdmitted()（进入队列时）启动；后续应将「排队等待超时」与「原生解码超时」拆开计时与上报，避免启动或突发请求排队时误报 queue_timeout。
- [ ] **ProvenanceEmbedderTest 1.4GB 临时文件开销**：app/test/provenance_embedder_test.dart 在测试大文件/边界场景时会构造约 1.4GB 的临时文件，占用较高磁盘 I/O 与空间；后续可改为稀疏文件、流式校验或更轻量的边界测试设计。

### Instagram 解析器改进

- [ ] Instagram 解析器提供同比例低清预览候选 `previewUrl`，保留列表缩略图，避免大图使用已裁切的封面。
- [ ] 两项改进一起走 parser 发布流程（manifestVersion +1、parser-v* tag、旧版 App 兼容验证）。

- [ ] **修复 Reel caption 提取**。离线 fixture `spec/fixtures/instagram/ig_reel.html` 第 79 行的 `caption.text` 含正文及 `#かき氷 #fyp`，对应的 `spec/fixtures/instagram/ig_reel.expected.json` 中输出 `caption` 为空。受影响的 Reel 正文未保存到历史库，已保存页无法搜索这段正文及其话题。后续用这组 fixture 验证解析输出与历史搜索。本项排在 v1.17 之外。
