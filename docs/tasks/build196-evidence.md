# 196 验证记录

196 是在线预览的第二阶段：悬浮窗在线播放，计费网络下的长按手势，以及 195 验收后的修正。

## 悬浮窗在线播放

- 复用 195 的匿名数据源和 `video_preview` 缓存（上限 128 MiB）。缓存标识与 App 查看器相同，同一视频不重复下载。
- 服务器不支持范围请求时，改用原来的完整下载，同样先确认。TikTok 仍走 App 内预览。
- 能完整缓存的视频循环播放，其余播放一遍后停止。
- Wi-Fi 下仍为按住看、松手关。

## 计费网络手势

- 长按后显示封面和“按住滑到此处松手，仅本次播放”，此时不固定。只用 1 字节请求取得大小。
- 滑到按钮上松手即确认，预览固定，点关闭才结束。在其他地方松手即取消并关闭。
- 按钮避开手指所在位置，原地松手不会误确认。手指移到按钮上时按钮变色并震动。
- 预览已固定或设为常驻时，点按按钮确认。
- 播放中从 Wi-Fi 切到计费网络，保留当前画面并重新确认。

## 前向缓冲

- 计费网络下缓冲到 15 秒停止，低于 10 秒再继续。Wi-Fi 保持 Media3 默认的约 50 秒。App 查看器和悬浮窗相同。
- 15 秒足以跨过短暂断网，中途退出时最多浪费约 15 秒的数据。10 到 15 秒的间隔让网络成段工作，不必持续小量请求。
- 计费网络下每个请求最多 2 MiB。否则播放器停止读取后，服务器仍可能继续发送，HTTP/2 窗口为 16 MB。
- 上限按时长计算，实际字节数随码率变化。确认弹窗的“还需下载”不变。
- 新测试发现并修复一处缺陷：确认后的第一个请求在网络检查之前就算好长度，会请求整个文件。

## 实况灰屏

- 原因未证实。已保存页的实况只会来自本地或云端，不走在线预览。
- 新增日志，只记录短哈希：
  - Dart：`live_press`、`live_consent`、`live_consent_result`、`live_ready`、`live_unavailable`、`live_failed`、`live_first_frame`、`live_end`，云端另有 `live_network`（wifi、cached、cellular、none）和 `live_prepare`。
  - 原生：`event=start cellular= cacheOnly=`、`prepare`、`size`、`surface`。
  - 本地实况的 `live_first_frame` 表示播放位置开始前进，或等待满 1 秒，不是真正的首帧回调。
- 修复可疑处：本地实况原先一就绪就撤掉封面，此时可能还没有画面，现在画面出现前保留封面。云端实况在播放位置前进前，画面后面透出封面。
- 需用 196 复现一次，根据日志确认。

## 队列“云端缺失”

- 被移除的条目原本就不计入角标，但仍计入队列总数和“正在备份”的分母，已修正。
- 移除后帖子状态仍为“云端缺失”，筛选按该状态匹配。重新备份由 `DriveUploadSchedulerTest` 覆盖。
- 未移除的“云端缺失”条目也不计入角标，角标只计进行中和排队的任务。

## 测试注入

- 195 的兼容分支靠比较函数是否被替换来判断。正式代码从不替换，因此不会在正式运行时触发。
- 现已改成 `@visibleForTesting` 的设置入口，界面只读取普通变量，不再判断是否被替换。`galleryNetworkPreview` 仍保留旧的比较方式，供 172、181、192、193 的测试使用。
- 流式播放由 `build195_stream_test.dart`、`PreviewStreamTest`、`PreviewPlaybackChannelTest`、`OverlayStreamTest` 覆盖。

## 修改的既有测试

`MeteredPreviewTest.aPeekStaysOpenForTheQuestionAndOneTapAccepts`，已获批准。

| 步骤 | 修改前 | 修改后 |
|---|---|---|
| 弹出确认 | 按钮可见，文字以“使用移动数据播放？”开头 | 保留，另要求包含“仅本次播放”，且 `pinnedPreview` 为 false |
| 在 (5,5) 松手 | 预览仍打开 | 删除。新规则是取消并关闭，由 `OverlayStreamTest.lettingGoElsewhereCancelsWithoutLoading` 覆盖 |
| 确认 | `prompt.performClick()` 后 `meteredPrompt` 为空 | 滑到按钮上，预览仍打开；松手后 `meteredPrompt` 为空，`pinnedPreview` 为 true，预览仍打开 |
| 确认之后 | 标题为“该资源地址不在允许范围内”，按钮隐藏 | 不变 |

## 单元测试内存

- `app/android/app/build.gradle.kts` 中单元测试 JVM 的上限由默认 512 MB 改为 1 GB，已获批准。只影响单元测试。
- 失败处：Android 单测阶段，195 的 `PreviewPlaybackChannelTest.changingToMobileDataStopsAndAsks`，`java.lang.OutOfMemoryError`。该测试生成约 92 MB 音频，每次请求再复制一段。
- 更早一次为测试进程崩溃：报告中有 `Java heap space`（播放器加载线程），最终崩在 Robolectric 的 SQLite 本地库。主因是 196 的新测试反复复制约 10 MB 音频，已改为按需生成。
- 诊断时另有一次本地库崩溃，当时在强制回收内存做采样，未确定是否同因。
- 去掉 `OverlayStreamTest` 后仍会碰到 512 MB 上限。Robolectric 为每个测试创建的 App 环境没有全部回收，30 秒时 27 个，60 秒时 132 个。引用来源未继续追查。
- 泄漏排查：`PreviewLeakTest` 让悬浮窗和查看器各开关 5 次，播放器、数据流、缓冲控制器、会话和面板全部被回收，播放与加载线程全部退出。Media3 全进程共用的 1 个空闲线程保留。`PlaybackCache` 只做了代码检查。

## 最慢的 Flutter 测试（只报告）

- 两轮都是 `v111_batch3_scroll_position_test.dart` 最慢，单文件 90 到 99 秒，机器较空闲时最低 34 秒。
- 345 个文件的加载时间总和超过执行时间总和。建议先拆分该文件，再合并零碎的小文件。

## 门禁

同一份源码（指纹 `9e45b798c4828e2e`）上串行执行两轮，每项自然退出。

| 项目 | 第一轮 | 第二轮 |
|---|---|---|
| Extension Vitest / Node | 358 / 34 通过，退出 0 | 358 / 34 通过，退出 0 |
| QR | 4 通过，退出 0 | 4 通过，退出 0 |
| 候选包 | 退出 0 | 退出 0 |
| 扩展构建 | 退出 0 | 退出 0 |
| 静态分析 | 0 error，退出 0 | 0 error，退出 0 |
| Flutter | 2246 通过、5 跳过，退出 0 | 2246 通过、5 跳过，退出 0 |
| Android | 550 项、1 跳过、0 失败，退出 0 | 550 项、1 跳过、0 失败，退出 0 |
| debug APK | 退出 0 | 退出 0 |

此前两次门禁因上述内存问题未通过，均从头重跑。门禁之后只增加了本文件。悬浮窗手势、真实视频解码、起播速度和实况灰屏需真机验证。

## 验证包

- `EasySave-1.19.0-dev+196.apk`，32,310,939 字节，versionName `1.19.0-dev`，versionCode 196。
- APK SHA-256 `73917ba2f6a3274ef2101797e405ca87a344f3a4cb90df4902e81b880ec9327c`。
- 签名证书 SHA-256 `08d7da286f2a84251ddfa85d1a49dc1b1d6b3ffc59ab7d117d8db783b0633907`，与 195 一致。
