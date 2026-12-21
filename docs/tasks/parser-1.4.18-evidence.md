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
