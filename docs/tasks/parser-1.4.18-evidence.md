# parser 1.4.18 — 2026-12-21 验证记录

## X syndication

开发机匿名 GET，未使用 Cookie、Authorization 或账号会话。四个 ID（包括历史成功对照）均返回 HTTP 403、`application/json; charset=utf-8`、`{"error":"Forbidden."}`。

| ID | 现有接口 | react-tweet features | yt-dlp Googlebot | Googlebot + lang |
|---|---|---|---|---|
| 2135014788677976157 | 403 | 403 | 403 | 403 |
| 2118566677374022101 | 403 | 403 | 403 | 403 |
| 2134901604734373916 | 403 | 403 | 403 | 403 |
| 2110916144072913327（历史对照） | 403 | 403 | 403 | 403 |

额外以第一个 ID 测试 Chrome UA、Accept、Referer、Origin，以及分别省略 token、lang，均返回同一 403。

参考 [react-tweet](https://github.com/vercel/react-tweet/blob/main/packages/react-tweet/src/api/fetch-tweet.ts) 和 [yt-dlp](https://github.com/yt-dlp/yt-dlp/blob/master/yt_dlp/extractor/twitter.py) 的当前源码，接口路径和 token 算法一致。现有证据定位到匿名接口拒绝请求，无法进一步确认服务端访问策略或网络来源限制，也没有验证成功的 manifest 配置修改。

TS `parseX` 原先只识别复数 `errors`，单数 `error` 会落入 URL ID 回退并返回空媒体成功。现在返回既有 `INVALID_PAGE`，不将通用 403 误判为需要登录。四份 `spec/fixtures/x/syndication_forbidden_*.json` 记录真实响应体，仅包含错误字段，期望结果与 App hook 一并回归测试。

## 191 待办 — 热更新检查

远端 `spec/v2/manifest.json` 实测 HTTP 200、JSON envelope，与 master 本地文件内容一致，parserVersion 1.4.17、manifestVersion 14。使用 App 公钥验证 Ed25519 签名通过，release parser.js 实测 HTTP 200 且 SHA-256 匹配。小红书所需配置字段通过静态核对。

`update_service.dart` 在 manifest verify 阶段捕获所有异常并返回 `reason=verify`；外层 `reason=format` 则覆盖验证后的配置检查、附件重定向、候选包校验及本地 release 状态等 FormatException。远端 manifest 格式或 HTML 错误页不能解释该日志分支。当前无法从 James 的单条日志定位具体异常。

191 应记录分阶段的安全错误码（如 `parser_state`、`parser_candidate`、`parser_redirect_limit`、配置字段名），检查真机 190 完整 ParserUpdate 日志、本地 release 状态/水位线和下载附件哈希；复现后修正确认的 App 侧问题，保留签名与回滚保护。

## 测试与候选包

- `npm run build:parser` 通过，生成的 App 内置资产与 TS 一致。
- `npm test` 通过：30 个 Vitest 文件、341 个测试（含所有 fixture）；33 个 Node 发布/一致性测试。
- 版本化 XHS 期望文件原样沿用 1.4.17 的三个向量，避免版本提升后回退到旧期望。
- `npm run build:candidate` 通过，本地未签名候选包生成成功。
- 仅在 James 授权后提交、合入 master、创建并推送 `parser-v1.4.18` tag。当前候选 manifestVersion 为 15。GitHub Actions 负责测试、签名、上传并回读验证附件，最后更新 `spec/v2/manifest.json`。

## James 审阅后复测 — 签名与 Origin

读取 [react-tweet PR #229](https://github.com/vercel/react-tweet/pull/229) 的实际 diff。签名并非名为 `signature` 的单个参数，参数名与值均由 ID 的十进制字符经过 32 位整数混合及确定性随机序列生成。每次循环重新采样范围，名称取随机数 base36 文本，值取 ID 乘随机字节后截取、反转、去零、再乘 π 并转成 base36。实现与 PR 运算顺序一致，未改变原 token 算法。

使用开发机匿名 GET，未携带 Cookie、Authorization 或账号会话。完整 react-tweet features 参数和省略 features 的最小请求均验证通过。下表为与当前 App Chrome UA 一致的最小请求实验（id、lang、token、动态签名参数、Origin）：

| ID | 签名 + Origin | 结果 |
|---|---|---|
| 2135014788677976157 | 200 | `TweetTombstone`，tombstone 为空，无法取得媒体 |
| 2118566677374022101 | 200 | `TweetTombstone`，平台明确说明账号已暂停 |
| 2134901604734373916 | 200 | 1 个视频，存在 720×1280 MP4 |
| 2110916144072913327（历史对照） | 200 | 1 张图片 |
| 2180000000000000000（虚构） | 404 | 无可解析 JSON |

对历史对照单独发送签名（无 Origin）和单独发送 Origin（无签名）分别得到 HTTP 403、`{"error":"Forbidden."}`。另一个超出有符号 64 位范围的虚构 ID `9999999999999999999` 得到 400；`1`、`12345678`、`1234567890123456789` 也得到 404。由此确认匿名接口新增的两个必要条件。两个 tombstone 的具体访问状态仍以平台响应为准。

四个 `syndication_signed_*.json` 记录真实 200 响应的媒体字段、ID 或 tombstone，剔除作者、正文、账号与会话信息；已有四个 403 fixture 保留。`spec/test-vectors/x-syndication-signature.json` 固定四个真实 ID 与虚构 ID 的实际请求向量。TS 新增 `calculateSignature`，请求 hook 可展开可选的 `&{signature}` 模板。当前发布配置暂未启用该占位符，待 191 同时具备 Origin 后启用，避免产生只有签名的无效配置。

### 191 必须处理的 App 请求契约

1. `app/lib/services/parse_service.dart` 的 JSON mode：WebView 仅执行 parser request/parse hook，真正网络请求由 Dart `http.get(uri, headers: headers)` 发出。headers 来自 `site.load.headers`，目前白名单只允许 User-Agent、Accept、Accept-Language、Referer；会拒绝 Origin 并抛出 `INVALID_PAGE`。
2. `spec/sites-manifest.schema.json` 的 `load.headers` 同样采用封闭属性列表，当前没有 Origin。191 需新增 Origin 声明和更新生成的 App 内置 schema，并调整 Dart JSON 请求白名单，允许 X syndication 使用固定值 `https://platform.twitter.com`。保留现有 HTTPS、主机校验及匿名请求约束，不扩大其他站点的请求权限。
3. 配置中为 X 的 endpointTemplate 添加 `&{signature}`，并在 `load.headers` 增加上述 Origin。由已实现的 TS hook 生成动态查询参数。191 增加原生请求契约测试，验证实际 URL、Origin、无 Cookie，并验证禁止其他 Origin 值。将真实 HTTP statusCode 传给 parse hook，覆盖 404 路径（目前只传 response body）。待新版 App 支持后再发布适配配置。
4. `INVALID_PAGE` 的 App 显示文案是“页面内容无法识别，可能已改版”，按钮为重试。现有 `X syndication returned an error.` 会被错误消息清理器识别为原始 error 文本，从而使用上述中文默认文案。没有“链接无效”的误导，无需修改通用文案；如需进一步区分 X 403，191 可使用“X 暂时无法返回帖子内容，请稍后重试”。

本分支保留 TS 错误处理修复及签名实现，未修改 App 业务逻辑。完整 X 热更新修复受 191 的 App 请求契约限制，不能直接发布。

复测结果：`npm run build:parser` 通过；`npm test` 全部通过（30 个 Vitest 文件、355 个测试，其中 X fixture/签名测试 29 个，发布及一致性 Node 测试 33 个）；`npm run build:candidate` 通过。当前候选包未签名，未提交、打 tag、推送或发布。

## 191 — James 确认方案 A

从 `feature/parser-1.4.18` 以普通 merge commit `965fc36` 合入 `feature/v1.19`。不额外发布 v1.18.1；parser-v1.4.18 与 v1.19.0 一起发布。未发布的 15 号候选 bundle 后续发生内容变化，按仓库规则将 manifestVersion 更新为 16。

旧版 schema 的实际验证表明，新增 `Origin` 会拒绝整份 manifest，只有签名占位符的配置可通过。最终方案保留 schema 和 manifest 请求头白名单原样，X endpointTemplate 增加 `&{signature}`；Dart 原生 JSON 请求仅在 X 站点、HTTPS 默认端口、精确主机 `cdn.syndication.twimg.com` 和路径 `/tweet-result` 时补固定 Origin。模块或 manifest 不能提供 Origin/Cookie，带 Origin 的请求禁止自动重定向，确保不会向其他路径或主机转发。真实 HTTP statusCode 传给 parse hook。生成的内置资产由同一 TS 和配置构建。

| 响应 | App 识别的既有错误码 | 展示文案 |
|---|---|---|
| 普通 tombstone | PRIVATE_OR_UNAVAILABLE | 帖子已删除或不可见 |
| 作者被暂停 | PRIVATE_OR_UNAVAILABLE | 作者账号已被暂停 |
| HTTP 404 | POST_NOT_FOUND | 帖子不存在 |
| HTTP 403 / `Forbidden.` | INVALID_PAGE | X 暂时无法返回帖子内容，请稍后重试 |

保留原本显式登录及年龄限制的分类。App 的消息清理器保留上述中文提示，无需新增错误码，也不改变其他站点的提示。v1.18.0 即使未传 statusCode，也能通过原始 `Forbidden.` 返回正确提示。旧版 schema 验证和小红书/IG 的新旧站点配置一致性纳入发布测试。

191 热更新诊断为 `event=check` 增加 `stage` 与安全 `code`，覆盖本地状态、manifest 请求与验证、配置、watermark、parser 下载、激活、选择及识别视图等阶段。已测试候选哈希错误产生 `stage=activate code=parser_candidate` 并保留原缓存与 watermark；配置错误记录受信任的字段名。190 真机单条 `reason=format` 日志无法追溯到确切异常，本轮未调整签名或回滚逻辑，等待新的分阶段日志定位。

首次 191 全量 Flutter 测试在本地跨日时触发既有瀑布流懒加载测试失败（2154 通过、5 跳过、1 失败）。其 200 条记录原以当前时刻逐秒递减，在午夜附近被划入两个日期组。将测试数据固定在当日中午，保留原有懒加载、滚动、缓存范围断言；定向复测通过。此后重新执行两轮完整门禁。

| 门禁 | 第 1 轮（重新执行） | 第 2 轮 |
|---|---|---|
| Extension Vitest | 358/358（30 文件） | 358/358（30 文件） |
| Node 发布及一致性测试 | 34/34 | 34/34 |
| Extension 生产构建、未签名候选包 | 通过 | 通过 |
| QR 脚本 | 4/4 | 4/4 |
| Flutter 静态分析 | 退出 0，64 非致命提示、0 error | 同左 |
| Flutter 测试 | 2155 通过、5 条既有条件用例跳过、0 失败 | 同左 |
| debug APK 构建 | 通过 | 通过 |
| Android 单测 | 502 项、1 跳过、0 失败、0 错误（92 suites） | 同左，使用 `:app:testDebugUnitTest --rerun` 确保实际执行 |

191 bundle SHA-256：`9f0a448779ec773b24f029373e0c5befa5a517b8b30cbf211ec88b2b0f6c166d`，manifestVersion 16，parserVersion 1.4.18。旧版 v1.18.0 的实际 APK schema 接受新配置，XHS/IG 站点配置与旧版完全一致；Origin 仍被旧版和新版 schema 拒绝。旧版 X 收到 403 响应可由新 TS 返回准确的 `INVALID_PAGE`，未在旧 APK 真机重复运行。

191 release 验证包 `app/build/app/outputs/flutter-apk/EasySave-1.19.0-dev+191.apk` 构建成功，大小 32,163,447 字节，实际 package `com.joopererer.easysave`、versionName `1.19.0-dev`、versionCode 191。

- APK SHA-256：`46e0875d9f3272aee692c964da54d1a310d0ce4c72d8d03fda4fb7139e2e2760`。
- `apksigner verify` 通过，证书 SHA-256：`08d7da286f2a84251ddfa85d1a49dc1b1d6b3ffc59ab7d117d8db783b0633907`，与 190 完全一致。
- 包内 parser 与 schema 字节均与仓库生成资产一致，manifest 中 bundle SHA-256 匹配。
- `adb devices -l` 确认设备 `ead4148c`，`adb install -r` 成功，随后查询已安装版本为 191 / `1.19.0-dev`。等待 James 真机验收，未启动 App 进行替代验收。
