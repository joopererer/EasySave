# 交接文档（HANDOFF）

> 给接手的 agent 会话：先读这一页，再读 `docs/roadmap.md` 与对应版本的
> `docs/tasks/*-evidence.md`。这里的约定与约束优先级高于任何“看起来更快”的做法。

## 1. 当前状态（截至 v1.16.1 发布准备）

- **App**：仓库内 `pubspec.yaml` 为 `1.16.1+162`（v1.16.1，versionCode 162），`app/lib/core/app_version.dart` 默认版本为 `1.16.1`。
- **数据库版本**：`history_db` 已从 v9 升级至 **v10**（新增 `free_space_journal` 待释放日志表，防止系统删除确认中途被杀掉导致状态不一致）。
- **包名（applicationId）**：`com.joopererer.easysave`（`app/android/app/build.gradle.kts` 中 `namespace` 与 Kotlin 源码包路径仍保持 `com.james.easysave`，原因：Android 构建中 `applicationId` 与代码 `namespace` 相互独立，保持 Kotlin 包名不变可避免大量类引用、ProGuard 规则与既有测试路径改动）。可直接覆盖安装 v1.13.0 / v1.14.0 / v1.15.0。
- **下载与云端传输链路**：`TransferService` 为默认统一传输服务（下载与 Google Drive 上传共用同一后台服务与合并通知）；「开发者选项」仍保留「使用旧下载链路（回退用）」开关（默认关闭）。
- **Google Drive 云备份、恢复与释放空间（v2.0 阶段 1–3）**：已完成登录授权（`drive.file` 范围）、自动备份、仅 Wi-Fi 策略、可续传上传队列、A/B/C 三套角标、Drive 网页删除识别、平台子目录归档、增量目录同步与「从 Google Drive 恢复」；**v1.16.0 新增**「释放空间」核心引擎与 `FreeSpacePage` 批量页面（实时 Drive 校验 + 流式 MD5 比对 + Live 图整组原子性 + 200 URI 分批删除 + `FreedThumbStore` 300MB 两级 LRU 离线缩略图 + 查看器「仅在云端」胶囊自动收起与原图在线加载复用）、长按直接进多选与「更多」菜单、统一多选操作栏。
- **下一步交互探索（多选操作栏实验，默认方案 C，A/B/D/现行仍保留在开发者选项中，最终方案待定）**：
  - **A 固定图标栏**：固定位置，不适用置灰，图标下方显示短名（分享、上传、释放、本地化、删除 + 更多），不是纯图标；
  - **B 自适应图标栏**：只显示适用操作，固定宽度槽位，同样带短名；适用超过 5 个时前 4 个 + 更多 + 删除；
  - **C 宫格面板（默认）**：161 已去掉收起功能（无手柄、无下滑收起），固定 2×4 宫格，不适用置灰，以浮层形式覆盖在列表上方，不改变列表大小；
  - **D 竖向列表面板**：161 已去掉收起功能（无手柄、无下滑收起），只显示适用操作，以浮层形式覆盖在列表上方，不改变列表大小；
  - **现行（legacy）**：v1.16.0 的 4 个文字胶囊按钮（分享、备份、释放、删除）+ 更多菜单；
  - A / B / C / D 进出多选时列表视口不变（MainShell 保留导航占位），现行对照仍按原方式布局。
  - 四种方案均保留适用帖子数角标与部分适用说明，纯图标时长按显示文字提示。
  - **定案后待清理**：确定最终方案后删除落选方案代码、开发者选项中的切换入口和"现行"兼容层，并处理 4 个固定为 legacy 的现有测试（`build137_history_ui_test.dart`、`build138_long_press_menu_test.dart`×2、`v115_p2_0a_test.dart`）。
- **高清预览与保存复用（v1.15.0）**：`PreviewHdCache`（无全局索引的每条目独立 `.json` + `.bin` 原子写盘，约 300MB LRU / 24h TTL）在主界面与悬浮球「选择下载」间共享；保存命中时由原生 `TransferService` 直接复用本地文件落盘（写入一致 XMP、触发 `ackHistoryWritten` 与 Drive 自动备份、同步悬浮球/通知/队列进度）。
- **内置 parser**：仓库 `app/assets/parser/` 为 **1.4.17 / manifestVersion 14**，
  bundle sha256 `f49a8928542842b2f6c1d1730c61815500d8c4ce790e50f4dc8be1bbd207eca1`。
- **parser 发布状态**：已发布。`master` 上的 merge commit
  `fdc9386` 打了 annotated tag `parser-v1.4.17`，Release 资产与
  `spec/v2/manifest.json` 已由 CI 更新，`tools/verify_v2_channel.mjs` 校验通过。
- **versionCode 规则**：v1.16.1 正式包使用 **versionCode 162**（v1.16.0 为 158，v1.16.1 开发/验证包用到 159–161）。**下一个正式 versionCode 必须 ≥ 163**。
- **App 发布状态**：v1.16.1 准备就绪（versionCode 162，待通用正式包真机回归通过后合入 `master`、打 tag 与推送）。

## 2. 分支与发布流程

### 2.1 分支

- `master`：随时可发版。所有变更都要经过分支 + **merge commit**。
- `feature/<名字>`：新功能；`hotfix/<名字>`：线上问题。
- 历史分支说明：`fix/parser-1.4.17` 留档不删除。

### 2.2 合并与 tag 规则

- 合并一律 `git merge --no-ff`，**不 squash、不 rebase、不 force push**，
  保证 tag 落在有完整上下文的 merge commit 上。
- 合并后在 `master` 上重跑全部测试；绿了才 push。
- App 版本 tag（`v1.14.0` 这类）只在真正发版时打；parser 走自己的
  `parser-vX.Y.Z`。
- **不改写历史**：已推送的提交、已打的 tag 一律不动。

### 2.3 parser 发布通道

1. parser 代码全在 `extension/src/`，用 `npm run build:parser` 生成
   `app/assets/parser/parser.js` 与 `builtin-manifest.json`。
2. `manifestVersion`（`config/parser-release.json`）**每次 bundle 内容变化都要 +1**；
   App 用它决定是否接受热更新，并与内置版本比较。
3. `spec/PARSER_VERSION` 与 `app/lib/generated/parser_version.dart` 由脚本同步，
   `npm test` 里的 freshness 检查会拦住不一致。
4. 发版：在 merge commit 上打 annotated tag `parser-vX.Y.Z` 并推送 →
   CI `release_parser.yml` 跑测试、构建、签名、上传 Release、回写
   `spec/v2/manifest.json`（该回写是一个 `chore(release)` 提交）。
5. 发布后校验：`node tools/verify_v2_channel.mjs <release-dir> spec/v2/manifest.json <parserVersion> <manifestVersion>`
   （先把 Release 的 `manifest.json` 与 `parser.js` 下载到一个目录）。

### 2.4 旧 App 兼容证明（worktree 做法）

改动 parser 后要证明旧 App 仍可用：

1. `git worktree add ../EasySave-wt/<tag> <tag>` 拉出每个要支持的旧版本
   （如 `v1.10.2`、`v1.10.3`、`v1.11.0`）。
2. 把**未跟踪**的新测试、harness 与新 fixture 拷进去（不修改任何已跟踪文件），
   再拷入新 bundle。
3. 在 worktree 里 `flutter test test/parser_1417_compat_test.dart`。
4. 用完 `git worktree remove --force` + `git worktree prune`。

### 2.5 验证包与正式包构建规则

- 测试包 / 验证包：可只构建单架构，如 `flutter build apk --release --build-number <N> --target-platform android-arm64`（体积约 24MB）。
- 正式发布包：必须与以往一致构建通用包（`flutter build apk --release`，支持全部目标平台与 ABI）；若改变打包方式或只发布特定架构，必须说明改变的理由并等用户确认。
- 报告里给出 `versionCode`、`versionName`、bundle sha256、包内
  `builtin-manifest.json` 的 `manifestVersion`/`sha256`、证书 SHA-256 指纹。
- 验证包与待回归正式包**不得**推送、不得打 tag，等真机验证通过后再发布。

## 3. 环境注意事项（Windows + PowerShell 7）

- Node 由 fnm 管理；每条命令先执行：
  `fnm env --use-on-cd --shell powershell | Out-String | Invoke-Expression`
  （`fnm` 在 `%LOCALAPPDATA%\Microsoft\WinGet\Links`，不在默认 PATH 时先补上）。
- `JAVA_HOME` 只在需要时**进程内**指向 `D:\Program Files\Android\Android Studio\jbr`，
  不要写进用户环境变量。
- `GRADLE_USER_HOME` 设为 `D:\dev-cache\gradle`。
- IDE 沙箱需要对 `D:\dev-cache` 与 `D:\Android\Sdk` 有读写权限；磁盘空间不足时停下来报告，不要修改临时目录或在仓库内创建临时目录。
- **所有文本文件必须 LF**（`.gitattributes` 为 `* text=auto eol=lf`）。
  PowerShell 的 `Set-Content`/`Add-Content`/`Out-File` 可能写成 CRLF，
  写完要检查并转换，否则 `git status` 会出现大量噪音。
- Windows 文件偶发被占用：`flutter test` / `gradlew` / 删除目录可能失败，
  重试或等进程退出；**不要强行结束不是你启动的进程**。
- 测试启动慢是常态（`flutter test` 约 2–6 分钟，`gradlew` 约 1–3 分钟）。
- Gradle 门禁前，如果 `app/build/app/outputs/flutter-apk/app-debug.apk` 不存在，先构建 debug APK（`SiteLinksCorpusTest` 依赖它）。

### 3.1 显式运行 v1.17 性能与截图测试

在 `app/` 中运行。常规 `flutter test` 在未设置对应环境变量时会跳过这些用例。

- 性能测试（PowerShell）：`$env:EASYSAVE_RUN_PERF='1'; flutter test --tags perf`。
- 截图测试（PowerShell）：`$env:EASYSAVE_SCREENSHOT_DIR='D:\dev-cache\screens\v117'; $env:EASYSAVE_SCREENSHOT_FONT='build/v117-screenshot-font.ttf'; flutter test --tags screenshots`。将字体路径替换为本机已有的中文字体文件。缺少目录参数或字体文件时会提示并跳过，截图写入指定的仓库外目录。
- 回到常规测试前清除这些变量：`Remove-Item Env:EASYSAVE_RUN_PERF,Env:EASYSAVE_SCREENSHOT_DIR,Env:EASYSAVE_SCREENSHOT_FONT -ErrorAction SilentlyContinue`。

## 4. 安全与流程约束（硬性）

- **签名密钥**（APK keystore、parser 签名私钥）不得读取、打印或复制；
  需要指纹时只读 APK 内的公钥证书。
- **不得读取、输出或记录任何 cookie 值**；日志与报告都要脱敏。
- **不得使用现有登录会话抓取页面**；fixture 只能依据公开匿名页面结构重写，
  并在文件头注明来源方式。
- **fixtures 只增不改**：既有 fixture 输入文件一个字节都不能动。
- 禁止的设备操作：卸载 App、清数据、删相册文件。
- 未经明确授权：不合并、不推送、不打 tag、不发 Release。
- **不改写历史**（不 amend 已推送提交、不 force push）。
- **测试不过不 commit**；不得以“环境缺失”为由跳过测试。
- 截止时间只用于本应很快的步骤，不能拿它当降级测试的理由。

## 5. 真机回归清单

- 下载与云备份完整发布前回归清单位于 **`docs/tasks/v1.14.md`** 第 4 节（A 部分沿用 `docs/tasks/v1.13.md` 第 7 节，B 部分为云备份验收）；历史版本基础回归见 `docs/tasks/v1.11.md` / `v1.13.md`。

## 6. 经验教训与下一步

### 6.1 v1.12–v1.14 核心架构经验

1. **统一原生调度与单一状态真源**：下载（`TransferScheduler`）与上传（`DriveUploadScheduler`）均由原生 `TransferService` 单线程 Actor 驱动；`DriveUploadScheduler` 中状态写入 `jobStore` 须先于对外暴露 `queuePausedReason`，进入网络等待前须先挂载 `networkWaiter` 再切状态并校验条件，避免 Actor 与 Worker 竞态。
2. **事件通道韧性**：跨引擎 EventChannel 在服务空闲停止/引擎销毁后可能静默断开；`TransferChannels` / `DriveUploadChannels` / `DrivePrototypeBridge` 需清理抛错的死 sink，Dart 侧订阅在 `onError`/`onDone` 指数退避重订阅并在重订阅及切回前台时拉取快照补齐。
3. **跨次去重以不可变标识为准**：因 provenance 写入下载时间戳会导致 MD5 变化，Drive 去重统一以 `appProperties.assetId`（`<platform>:<postId>#<itemIndex>:<role>`）为准，`badgeKey` 与原生 `buildMediaAssetId` 保持单一规则。

### 6.2 已修复与已知技术债

- **已修复（v1.15.0 / build 118）**：`GalleryLocatorService._unreadableIds` 导致的刚下载视频偶发误显「不在本机」问题已通过增加 TTL、在 `onFilesRewritten` / 发布新 `mediaId` 时清理及原生 `checkMediaPresent` 复核修复。
- **技术债与待办（详见 `docs/roadmap.md` 技术债章节）**：
  - 缩略图加载与相册重操作共用 `photo_manager` 原生线程池导致偶发阻塞，以及看门狗排队/解码超时拆分；
  - `SelectPanelSavedPreviewTest` 使用固定 `Thread.sleep(300)` 的异步等待竞态；
  - `ProvenanceEmbedderTest` 约 1.4GB 大临时文件构造。

### 6.3 下一个版本（v1.14 之后）可以移除的旧代码清单

> v1.14.0 按既定边界仍保留以下兼容代码，下一版本在确认存量用户升级完成且无需回退后可统一清理：

1. `app/pubspec.yaml` 中的 `background_downloader` 依赖及 `vendor/background_downloader`，以及对应的原生初始化、权限请求与数据库读取/清理调用（`FileDownloader()`）；
2. `app/lib/services/download_manager.dart` 中的旧链路轮次与并发补丁代码：`round`、轮次抢占（`round_preempt`）、过期任务采纳（`adopt_stale_complete`）、僵尸任务二次取消（`zombie_task`）、`auto_resume` 退避定时器、`ResumableDownloadStore` 临时文件接管与 `_cleanupTransferOrphanLegacyTasks`；
3. `app/lib/services/download_manager.dart` 中的 `_migrateLegacyBatchIfNeeded` 一次性迁移逻辑；
4. `app/lib/pages/mine_page.dart`（开发者选项）与 `app/lib/services/settings.dart` 中的「使用旧下载链路（回退用）」（`useLegacyPipeline`）与「断网不自动续传（停在『点继续』）」（`manualResumeOnlyOnDisconnect`）开关及相关分支。
5. `app/lib/pages/history_page.dart` 中的 `_confirmClearAll`（原「清空历史记录」菜单入口已于 v1.15 收尾移除：按 catalog 原则整库清空风险过大，入口已下线但保留实现待统一评估清理）。

### 6.4 v1.15 之后的演进计划

1. **已完成（v1.15.0）**：`GalleryLocatorService._unreadableIds` 误判修复；v2.0 阶段 2（Drive 目录增量同步、换机恢复、仅在云端筛选、云端缩略图、高清预览与保存复用、滚动条与已保存页启动/滑动优化）。
2. **下一步：v1.16「释放空间」（v2.0 阶段 3）**：
   - 已确认备份至 Google Drive 的媒体支持手动删除本机相册副本并保留历史记录与「仅在云端」状态，释放手机存储空间；
   - 后续按规则自动释放空间。
3. **更远期规划**：实况照片合成为系统动态照片（先小米 MicroVideo）、历史页标签与分类目录、新平台评估（见 `docs/roadmap.md`）。
