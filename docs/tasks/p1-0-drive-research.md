# P1-0 Google Drive 云备份技术调研

> 状态：调研与原型设计完成；标记为「未确认」或「待真机实测」的项目需在真机验证包上实测后补齐。

---

## 1. 授权方案：Credential Manager + GIS `AuthorizationClient`

### 1.1 分离认证与授权的官方推荐架构
- **登录身份（Authentication）**：使用 Android Jetpack **Credential Manager**（`androidx.credentials:credentials` + `androidx.credentials:credentials-play-services-auth`）配合 **Sign in with Google**（`com.google.android.libraries.identity.googleid:googleid`），通过 `GetGoogleIdOption` 传入 Web 客户端 ID：
  - `serverClientId = "911704689084-dam8bmq87qtprje90q1jnd43p39upki7.apps.googleusercontent.com"`
  - 获取 `GoogleIdTokenCredential`（包含用户邮箱、显示名、头像与 ID Token）。
  - 退出登录时调用 `CredentialManager.clearCredentialState(ClearCredentialStateRequest())`。
  - 官方文档：
    - [Authenticate users with Sign in with Google (Credential Manager)](https://developer.android.com/identity/sign-in/credential-manager-siwg)
    - [Credential Manager Jetpack overview](https://developer.android.com/training/sign-in/credential-manager)
- **API 授权（Authorization）**：使用 Google Identity Services（`com.google.android.gms:play-services-auth`）的 `Identity.getAuthorizationClient(context).authorize(AuthorizationRequest)` 按需申请 `https://www.googleapis.com/auth/drive.file` scope。
  - 若 `AuthorizationResult.hasResolution() == true`，说明用户尚未授予该 scope 或授权已失效，必须通过 `Activity` 启动 `authorizationResult.pendingIntent` 弹出系统授权页，并在结果回调中调用 `getAuthorizationResultFromIntent(data)`。
  - 若 `AuthorizationResult.hasResolution() == false`，可直接通过 `authorizationResult.accessToken` 获取 OAuth 2.0 access token。
  - 官方文档：
    - [Authorizing Google APIs on Android (GIS AuthorizationClient)](https://developers.google.com/identity/authorization/android)
    - [AuthorizationClient API Reference](https://developers.google.com/android/reference/com/google/android/gms/auth/api/identity/AuthorizationClient)

### 1.2 后台前台服务（`dataSync`，无 `Activity`）静默取 Token 能力分析
- **API 签名支持**：`Identity.getAuthorizationClient(Context)` 接受任意 `Context`（包括 `Service` / `ApplicationContext`），不强制要求 `Activity`。
  - 官方参考：[Identity.getAuthorizationClient(Context)](https://developers.google.com/android/reference/com/google/android/gms/auth/api/identity/Identity#getAuthorizationClient(android.content.Context))
- **已授权后的静默获取**：根据 Google Identity Services 文档，用户一旦在前景 `Activity` 中授予过 `drive.file` 权限，后续在无 `Activity` 的前台服务（如 `TransferService`，`foregroundServiceType="dataSync"`）中以同一账户（建议在 `AuthorizationRequest.Builder` 中通过 `setAccount(Account)` 指定当前登录账号，避免多账号歧义）调用 `authorize()` 时，Google Play Services 会在本地凭据缓存有效时静默返回 `hasResolution() == false` 与 `accessToken`。
- **Token 有效期**：标准 Google OAuth 2.0 `access_token` 有效期通常为 **3600 秒（1 小时）**。refresh token 由 Google Play Services 底层托管，App 不直接持有也不持久化。
  - 官方参考：[Google OAuth 2.0 for Mobile & Desktop Apps](https://developers.google.com/identity/protocols/oauth2/native-app)
- **过期后如何续期**：
  - 当 `access_token` 过期或 Drive API 返回 `HTTP 401 Unauthorized` 时，在后台再次调用 `Identity.getAuthorizationClient(context).authorize(request)`，由 Play Services 使用底层托管的授权状态静默换取新的 `access_token` 并重试一次请求。
  - **未确认**：若 Play Services 本地缓存了刚刚过期的 `access_token`，连续调用 `authorize()` 是否一定会立即返回新 token（还是可能短暂返回同一缓存 token）。原型在收到 `401` 时会重新调用 `authorize()` 并重试一次；若仍失败则标记为需重新授权。
- **必须回到 UI 重新授权的场景**：
  1. 首次使用尚未授权 `drive.file`；
  2. 用户在 Google 账号安全设置中手动撤销了 EasySave 的访问权限；
  3. OAuth Consent Screen 处于 **Testing（测试）模式**，非内部应用授权超过 **7 天** 导致底层 refresh token 失效；
  4. Google 账号密码修改、安全风控或设备上移除了该 Google 账号；
  5. 调用 `authorize()` 返回 `hasResolution() == true`（后台 Service 无法弹窗，必须挂起任务并通知用户点击通知回到 UI 完成 `PendingIntent` 授权）。
- **真机实测结果（用户已确认）**：
  - 前台登录、申请 `drive.file`、创建 `EasySave` 文件夹、分片上传均成功；Drive 上文件可正常播放、大小一致；
  - 首次授权后，后续调用 `authorizeDriveScope` 均静默成功（`silent_ok=true`）；
  - **待补充实测**：切到后台后在 `TransferService`（`dataSync` 前台服务，无 `Activity`）中调用 `authorize()` 并列出 `EasySave` 文件夹文件数（原型页已提供「后台服务测试」入口）。

---

## 2. `drive.file` Scope 分类、测试模式限制与正式发布审核

### 2.1 Scope 分类
- 根据 Google Drive API 官方文档，**`https://www.googleapis.com/auth/drive.file`**（仅访问本应用创建或用户显式打开的文件/文件夹）与 `drive.appdata` 均被明确列为 **Non-sensitive（非敏感，官方推荐）** scope，**不属于** Sensitive 或 Restricted scope（`drive`、`drive.readonly` 等全盘权限才属于 Restricted）。
- 官方文档：[Google Drive API Scopes](https://developers.google.com/workspace/drive/api/guides/api-specific-auth)

### 2.2 Testing（测试）模式 vs Production（正式）模式限制
- **Testing 模式限制**：
  - **测试用户数上限**：最多 **100 名** 测试用户（需在 Google Cloud Console → Test users 手动添加）。
  - **7 天授权失效**：处于 **Testing** 状态时，签发给外部测试用户的授权（refresh token）会在 **7 天** 后自动过期，需重新授权。
- **仅使用 Non-sensitive scope 切换至 Production 后**：
  - **7 天过期规则**：**不再适用**（Testing 模式特有的 7 天失效限制解除）。
  - **100 名用户上限**：**解除**（Testing 模式的 100 名测试用户限制解除；100 名新用户终生上限仅针对未通过审核的 Sensitive / Restricted scope，不适用于纯 Non-sensitive scope）。
- 官方文档：[OAuth API verification FAQs](https://support.google.com/cloud/answer/10311615)

### 2.3 正式发布需要的审核项（仅 Non-sensitive scope）
- 因为 `drive.file` 属于 **Non-sensitive** scope，切换到 Production **不需要** 敏感/受限权限的数据访问审核（也不需要 CASA 安全审计或录屏说明 scope 用途）。
- **品牌验证（Brand Verification）**：仅当需要向外部用户展示自定义应用名称与 Logo、避免出现未验证警告时，需完成轻量级的品牌验证，包含以下 4 项：
  1. **应用名称（App Name）**：需与首页展示的应用名称一致；
  2. **应用 Logo（App Logo）**：符合 Google 品牌规范；
  3. **隐私政策链接（Privacy Policy URI）**：托管在已授权域名下，且在应用首页有链接；
  4. **授权域名（Authorized Domains）**：通过 Google Search Console 验证域名所有权。
- 官方文档：[OAuth API Verification / Brand Verification](https://support.google.com/cloud/answer/9110914)

---

## 3. 上传方式对比：OkHttp 5.5.1 直调 Drive REST v3 vs `google-api-client`

| 对比维度 | 方案 A：OkHttp 5.5.1 直调 Drive REST v3（推荐） | 方案 B：引入 `google-api-client` + `google-api-services-drive` |
|---|---|---|
| **APK 体积增量** | **~0 KB**（项目已内置 `com.squareup.okhttp3:okhttp:5.5.1`） | **约 +1.5 MB ~ +2.5 MB**（含 `google-http-client`、`google-oauth-client`、Jackson/Gson、Guava 子集等传递依赖，且需额外 ProGuard/R8 规则） |
| **依赖许可证** | **Apache-2.0**（OkHttp 已在项目中，无新增三方传输库） | Apache-2.0，但引入大量传递依赖需逐一核查版本与冲突 |
| **断点续传与分片可控性** | **极高**：完全掌控 `POST ?uploadType=resumable`、8 MB 分片 `PUT`、`Content-Range: bytes */<total>` 偏移量查询、`308 Resume Incomplete` `Range` 头解析、401 刷新重试、404/410 会话重建，且可直接复用 `TransferService` 协程/限速/日志脱敏体系 | **较低**：`MediaHttpUploader` 封装了内部循环与状态，分片断点持久化（保存 session URI 跨进程恢复）、自定义脱敏日志、与 `TransferService` 串行调度集成均需绕过或魔改内部回调 |
| **开发维护成本** | 仅需 3 个 HTTP 端点（创建文件夹/查询、初始化 resumable 会话、分片 `PUT`），代码量约 300 行，易于用 `MockWebServer` 100% 单元测试覆盖 | 需适配其 `HttpRequestInitializer` 与异步线程模型，单元测试需 mock 客户端抽象层 |

- **结论**：**强烈倾向方案 A（基于现有 OkHttp 5.5.1 直调 Drive REST v3）**。零体积增量、无新许可证风险、与 `TransferService` 的日志脱敏和断点续传架构天然一致。
- 官方文档：[Google Drive API v3 - Upload file data (Resumable upload)](https://developers.google.com/workspace/drive/api/guides/manage-uploads#resumable)

---

## 4. 去重方案评估：使用 `appProperties` 存 `assetId`

- **背景问题**：EasySave 在下载或改写文件时会在 XMP/UUID 中写入下载时间戳（provenance），导致同一条媒体每次下载生成的本地文件 **MD5 均不同**，因此无法仅靠文件 MD5 判断云端是否已备份。
- **方案设计**：
  - 上传初始化（`POST https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable`）时在 JSON metadata 中写入：
    ```json
    {
      "name": "...",
      "parents": ["<folderId>"],
      "appProperties": {
        "assetId": "<platform>:<postId>#<itemIndex>"
      }
    }
    ```
  - 备份前查询去重：调用 `GET https://www.googleapis.com/drive/v3/files`，参数 `q` 为：
    `appProperties has { key='assetId' and value='<platform>:<postId>#<itemIndex>' } and trashed = false`
- **优势与约束**：
  1. `appProperties` 是 **应用私有** 的键值对，只有创建该文件的 EasySave（同一 Cloud 项目）可读写，其他 Drive 应用不可见也不会误改；
  2. 单个文件最多支持 100 个属性，单个 key + value UTF-8 编码总长度上限 **124 字节**（`<platform>:<postId>#<itemIndex>` 通常在 20~50 字节，远低于 124 字节上限）；
  3. 上传后仍应比对服务端返回的 `md5Checksum` 与本地文件 MD5，用于校验**单次传输完整性**（而非跨次下载去重）。
- **边界情况**：若用户在 Drive 网页端将文件移入回收站，需在查询中加 `trashed = false`；若用户从回收站恢复或手动删除，下一次查询结果准确反映当前状态。
- 官方文档：
  - [Add custom file properties (`appProperties`)](https://developers.google.com/workspace/drive/api/guides/properties)
  - [Search for files and folders (`appProperties has`)](https://developers.google.com/workspace/drive/api/guides/search-files)

---

## 5. Drive 目录结构提案（草案，未定稿）

为兼顾用户可读性与去重/跨设备恢复效率，提出以下两种方案供 P1-1 评审定稿：

### 方案 A（推荐）：按平台分目录 + 帖子元数据 JSON
```text
EasySave/                          # 根目录（drive.file 下由 App 创建并持有）
├── posts/                         # 帖子级元数据快照（供换机恢复历史记录）
│   ├── xhs_<postId>.json
│   └── ig_<postId>.json
└── media/                         # 或直接放在 EasySave/<platform>/
    ├── xiaohongshu/
    │   └── <postId>_1.jpg
    ├── instagram/
    │   └── <postId>_1.mp4
    └── x/
        └── ...
```
- **优点**：用户在 Google Drive 网页/客户端打开 `EasySave/` 时结构清晰，按平台归档；`posts/*.json` 与媒体文件分离，恢复时先拉取 `posts/` 即可重建历史列表，再按 `appProperties.assetId` 关联媒体。
- **缺点**：创建多级文件夹需要缓存 `folderId`（可通过内存/SQLite 缓存 `<parentId>/<name> -> folderId`，若 404 再重建）。

### 方案 B：扁平媒体目录 + 汇总索引
```text
EasySave/
├── index/                         # 增量备份清单或分片 JSON
│   └── backup_manifest.json
└── <platform>_<postId>_<idx>.<ext>
```
- **优点**：只需维护 `EasySave` 根目录一个 `folderId`，API 请求次数最少。
- **缺点**：媒体数量上千后，单个文件夹在 Drive UI 中浏览体验较差。

> 建议 P1-1 采用 **方案 A**：根目录 `EasySave/` 下设 `posts/` 与按平台命名的子目录（`xiaohongshu/`、`instagram/`、`x/` 等），并用 `appProperties.assetId` 作为唯一逻辑主键（不依赖文件名或目录位置做去重）。

---

## 6. 新增依赖与许可证清单（P1-0 原型）

| 依赖坐标 | 版本 | 许可证 | 用途 |
|---|---|---|---|
| `androidx.credentials:credentials` | `1.5.0` | Apache-2.0 | Jetpack Credential Manager 核心库 |
| `androidx.credentials:credentials-play-services-auth` | `1.5.0` | Apache-2.0 | Play Services 凭据提供方适配 |
| `com.google.android.libraries.identity.googleid:googleid` | `1.1.1` | Apache-2.0 | Sign in with Google ID Token 解析 |
| `com.google.android.gms:play-services-auth` | `21.3.0` | Android Software Development Kit License / Google APIs Terms（非 GPL/AGPL/MPL） | `Identity.getAuthorizationClient()` 申请 `drive.file` 权限 |
| `com.squareup.okhttp3:okhttp`（已有） | `5.5.1` | Apache-2.0 | Drive REST v3 请求与分片上传 |
| `com.squareup.okhttp3:mockwebserver`（已有 test） | `5.5.1` | Apache-2.0 | Drive 上传器单元测试 |

> 已核查：无任何 GPL / AGPL / MPL 依赖。

