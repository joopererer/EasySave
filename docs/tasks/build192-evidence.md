# 192 验证记录

## 热更新

191 APK 的 `PackageInfo.version` 为 `1.19.0-dev`。签名 manifest 验证后，`supportsApp` 把这个值传给 `compareAppVersions`，旧版只接受三段数字和构建元数据，抛出 `FormatException('manifest_version')`。因此 190/191 即便面对不同远端序号，也能在相同阶段失败。192 校验完整版本字符串，按三段核心版本比较最低 App 要求。签名校验、结果码和回滚保护保持原有行为。两个既有更新测试原样保留。

## X 预览与界面

- 291 MB 视频的应用内预览先通过 Dart 完整下载到私有临时文件，生成文件后才初始化播放器。下载走独立的原生传输路径。191 的 `ClientException` 无法区分连接或读取阶段，没有根据认定 Cookie 是失败条件。
- 192 仍通过现有媒体请求策略预览。日志区分连接、响应头、传输和超时，只记录阶段、状态、字节和耗时。读取闲置超时为 30 秒，传输失败会清理部分文件。已知响应总长度时显示百分比，未知长度时显示已加载 MiB。网络加载失败提示“视频较大，加载失败，可直接保存后观看”，可重试。没有变更 Cookie 规则。
- v1.18 的 Media3 播放桥接和 DataSource 深度绑定 Drive 的账号、缓存、网络和播放会话。v1.20 将独立实现匿名 DataSource、逐跳安全校验、Range、取消和超时，以及原生桥接和 Flutter 控制器生命周期适配，预计 1–2 个阶段。
- X 明确返回账号暂停时保持 `PRIVATE_OR_UNAVAILABLE` 并结束请求，含义不明确的 tombstone 仍可尝试已登录会话。有效的结构化业务错误已停止写入 `ParseMismatch`。
- 首页失败卡右上角提供关闭按钮。下载预览只有一项时固定选中并隐藏勾选控件。多项网格和全屏下载预览中，选择图标独立于画面与播放手势。历史查看器的既有多选操作保留。

## 启动诊断

- `CdnImage._fetchBytes` 在没有可用封面候选时抛出 `StateError`。`FlutterError.onError` 原先把框架 image resource service 报告的预期图片失败也持久化成下次启动的崩溃。192 只排除匹配来源、消息及栈顶的这一已知情况。图片诊断和框架的原错误处理仍保留。
- `max_inflight` 是 Dart 诊断的未结请求数。watchdog 可以在实际解码前登记并计时，因此 `max_inflight=88` 与 84 条 `queue_timeout` 不能直接解释为 88 个 native 解码任务。后续需要分离准入、排队、解码和迟到帧计时，并复查可见区域准入。已列入技术债。
- Roadmap 中 P2–P4 顺延为 193–195。

## 门禁

两轮均通过 Extension Vitest 358 项、Node 发布及一致性 34 项、QR 4 项、Flutter 2172 项（5 项既有条件用例跳过）、Android 502 项（1 跳过、0 失败），以及候选包、扩展和 debug APK 构建。静态分析两轮均无 error。第一轮静态分析报告一处新增的大括号风格提示，已补齐并在第二轮复检。

## 验证包

- `EasySave-1.19.0-dev+192.apk`，32,163,447 字节，实际 versionName `1.19.0-dev`，versionCode 192。
- APK SHA-256 `e4dd0781c53908ef3b26107e3cd6406c493b49c6bca9e3480bf65217a638d50b`。
- 签名证书 SHA-256 `08d7da286f2a84251ddfa85d1a49dc1b1d6b3ffc59ab7d117d8db783b0633907`，与 191 一致。内置 parser 1.4.18、manifestVersion 16，bundle SHA-256 `9f0a448779ec773b24f029373e0c5befa5a517b8b30cbf211ec88b2b0f6c166d`。
- ADB 确认设备 `ead4148c`，`adb install -r` 成功。查询确认设备已安装 `1.19.0-dev` / 192。留给 James 进行真机功能验收。
