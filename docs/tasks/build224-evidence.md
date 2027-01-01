# 构建 224 验证记录

方案见 [build224-plan.md](build224-plan.md)。代码：`f356fd9`。224 是 v1.20.0 的发布候选版（James 2027-01-01 决定）：复测通过后，真机回归和 v1.19.1 升级测试都用这个包，不再重新构建。

## 相关测试和对照

- Flutter：清空日志、“我的”页、日志通道、来源信息共 5 个文件，24 项通过。
- 原生：`NativeLogEventsTest`、`DriveMismatch223Test`、`DriveMismatch224Test` 共 16 项通过。
- 新用例“清空后的关键事件接在原有的后面”第一次失败：用例一次写 900 条事件，等结果超过 10 秒。这是用例写法的问题，改为先放一个接近上限的文件再写几条。
- 对照：把 `NativeLog.kt` 和 `DriveMismatch.kt` 换回旧代码，与改动有关的 5 项失败，其余 11 项通过。之后恢复，前后 `git diff` 完全相同。

## 门禁 `v1.20-224`（2027-01-01）：两轮 ALL_OK

启动前等待 5.1 分钟，最后 5 分钟占用 2.6、1.5、2、2.7、2 个核。两轮代码指纹相同：`49d7fa51233e0bf8`。

| 步骤 | 第一轮（秒） | 第二轮（秒） |
| --- | --- | --- |
| extension | 26 | 20 |
| qr | 0 | 0 |
| candidate | 3 | 2 |
| extbuild | 5 | 3 |
| analyze | 23 | 19 |
| flutter | 393（2636 通过、5 跳过） | 531（2636 通过、5 跳过） |
| android | 342 | 186 |
| apk | 172 | 51 |

两轮 `delete_database_timeouts=0`。

## 签名包（发布候选）

2027-01-01 用同一份代码（`f356fd9`，之后只改文档）重新构建，含三种架构。James 同意不重跑门禁。

- `EasySave-1.20.0+224.apk`，包名 `com.joopererer.easysave`，versionName `1.20.0`，versionCode 224，79661785 字节，构建 325 秒，之后已执行 `gradlew --stop`。
- 证书与以往一致（`08d7da28…3907`），SHA-256 `0d0d2a5357ada43dce41c9566fe88568f9f6a302f683ee4def331406b9e99aca`。
- 三种架构都有 App 主体，大小（字节）与 v1.19.1 相近：

| 文件 | v1.19.1 | 224 |
| --- | --- | --- |
| arm64 `libapp.so` | 11797424 | 12059568 |
| arm64 `libflutter.so` | 11317712 | 11317712 |
| armv7 `libapp.so` | 12976732 | 13288028 |
| armv7 `libflutter.so` | 8276324 | 8276324 |
| x86_64 `libapp.so` | 12256176 | 12518320 |
| x86_64 `libflutter.so` | 12564816 | 12564816 |

- 内置的 `parser.js` 和 `builtin-manifest.json` 与 v1.19.1 标签里的完全相同（parser 1.4.19）。
- mapping 已替换到 `release-mappings/v1.20.0/`（不入库），内容与旧包的相同。
- 2027-01-01 18:15 覆盖安装到 James 的手机，数据保留。手机上的安装包 SHA-256 与上面一致。之后的真机回归和升级测试都用这个包。

### 作废的旧包

第一次构建的 224 沿用了测试包的参数 `--target-platform android-arm64`，只含 arm64 的 App 主体，32967103 字节，SHA-256 `ad807c2c371227a90b0ad3ceeb252f107ce2e5bca432a9d6f347df7f451ceb4e`。**已作废，不得发布。**

- 原因：v1.18.0、v1.19.0、v1.19.1 的正式包都含三种架构。旧包里有几个插件的 armv7 和 x86_64 库，所以这些设备能装上，但缺少 `libflutter.so` 和 `libapp.so`，预计打不开。
- 它在 17:53 装到过手机，18:15 被新包替换。两个包的 arm64 `libapp.so` 和 `classes.dex` 逐字节相同，所以这段时间在手机上看到的行为同样有效。

## 升级测试模拟器

- 虚拟设备 `easysave_upgrade`，位于 `D:\Android\avd`（`ANDROID_AVD_HOME`），使用已有的 Android 15 镜像（x86_64，含 Google Play），没有下载新镜像。首次启动并安装 v1.19.1 后占用 3.1 GB。
- 镜像的 `abilist` 是 `x86_64,arm64-v8a`，可以运行 arm64 程序。
- v1.19.1 正式包 SHA-256 `9287007517d5ccaac4c5eb3c883191dc845f3847a33d2325ec76d3a58af1c9bc`，与 GitHub Release 上的一致；证书 `08d7da28…3907`，versionCode 206。用 `adb install --abi arm64-v8a` 安装，`primaryCpuAbi=arm64-v8a`。
- v1.19.1 能打开，首次显示用了约 16 秒，没有崩溃。停在相册权限弹窗，造数据由 James 操作。

### v1.19.1 升级到 224（2027-01-01）

James 在 v1.19.1 里造的数据：

| 帖子 | 平台 | 标签 |
| --- | --- | --- |
| IG-1 | Instagram | `beauty`、`收藏` |
| IG-2 | Instagram | `beauty`、`stocking` |
| X-1 | X | `beauty`、`收藏` |
| X-2 | X | 无 |

改过的设置：自动检测剪贴板关，悬浮球开，大图预览常驻开，图片格式为原始格式。

用 `adb install -r --abi arm64-v8a` 从 versionCode 206 覆盖安装到 224，没有清数据，没有手动打开 App：

- versionName `1.20.0`，versionCode 224，`primaryCpuAbi=arm64-v8a`；设备上的安装包 SHA-256 与发布候选包一致。
- 首次安装时间不变，相册权限保留，`Pictures/EasySave` 里升级前后都是 24 个文件。
- 安装后日志里没有崩溃记录。

James 在 App 内检查，**全部通过**：

- 4 个帖子都在。
- 标签和收藏正确：原来的“收藏”标签合并为内置的 ⭐ 收藏，没有重复。
- 标签视图里各标签的帖子数量正确。
- 四项设置保持不变。
- 升级后下载新帖子正常。

备份记录和旧备份核对需要登录 Google 账号，James 的结果里没有提到，这次不算测过。模拟器保留到发布后再删除。

## 真机回归（2027-01-01，James 的手机）

| 项目 | 结果 |
| --- | --- |
| 从 223 覆盖安装到 224 | 通过，数据保留 |
| 212 批量补写来源信息 | 日志为 `Backfill candidates: 0 files (from 1730 total)`，没有需要补写的文件，手机上的文件没有被修改。授权弹窗没有出现，未测到，以单元测试为准 |
| 帖子菜单的“重新备份” | 通过，3 个文件重新上传，校验通过 |
| 220：删除帖子后，残留的“云端缺失”不再显示在队列 | 通过，`missing_hidden count=1 reason=post_deleted` |
| 218：组的暂停和继续 | 未测，以单元测试为准 |
| 218：上传队列里的“重新备份”和“移除” | 未测，以单元测试为准 |
| 224：`blocked_file` 每种原因至少一行 | 未测。日志里没有 `scan_end`，这个包上没有运行过“立即检查”。以单元测试为准 |
| 224：“清空日志”保留关键事件 | James 没有单独报告，以单元测试为准 |

日志里 15 次上传校验全部为 `md5_match=y`，没有错误、警告或崩溃记录。

`local_md5` 那个文件仍未找到，不阻塞发布，移到 v1.21。
