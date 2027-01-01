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

## 签名包

- `EasySave-1.20.0+224.apk`，包名 `com.joopererer.easysave`，versionName `1.20.0`，versionCode 224，32967103 字节，构建 460 秒，之后已执行 `gradlew --stop`。
- 证书与以往一致（`08d7da28…3907`），SHA-256 `ad807c2c371227a90b0ad3ceeb252f107ce2e5bca432a9d6f347df7f451ceb4e`。
- 内置的 `parser.js` 和 `builtin-manifest.json` 与 v1.19.1 标签里的完全相同（parser 1.4.19）。
- mapping 保存在 `release-mappings/v1.20.0/`（不入库）。
- 2027-01-01 17:53 从 223 覆盖安装到 James 的手机（`adb install -r`），数据保留，未启动 App。等待真机复测。

## 架构与以往正式包不同（待 James 决定）

224 的构建参数沿用测试包的 `--target-platform android-arm64`，只含 arm64 的 App 主体。核对后发现 v1.18.0、v1.19.0、v1.19.1 的正式包都含三种架构（arm64、armv7、x86_64），v1.19.1 为 78792861 字节。

- 224 里仍有几个插件的 armv7 和 x86_64 库，所以这些设备能装上，但缺少 `libflutter.so` 和 `libapp.so`，预计打不开。
- 因此这个 224 不能直接作为 v1.20.0 发布。发布包要去掉 `--target-platform` 重新构建。

## 升级测试模拟器

- 虚拟设备 `easysave_upgrade`，位于 `D:\Android\avd`（`ANDROID_AVD_HOME`），使用已有的 Android 15 镜像（x86_64，含 Google Play），没有下载新镜像。首次启动并安装 v1.19.1 后占用 3.1 GB。
- 镜像的 `abilist` 是 `x86_64,arm64-v8a`，可以运行 arm64 程序。
- v1.19.1 正式包 SHA-256 `9287007517d5ccaac4c5eb3c883191dc845f3847a33d2325ec76d3a58af1c9bc`，与 GitHub Release 上的一致；证书 `08d7da28…3907`，versionCode 206。用 `adb install --abi arm64-v8a` 安装，`primaryCpuAbi=arm64-v8a`。
- v1.19.1 能打开，首次显示用了约 16 秒，没有崩溃。停在相册权限弹窗，造数据由 James 操作。
