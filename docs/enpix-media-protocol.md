# Enpix Media Protocol v1

> 状态：M0 已实现（Go 网关）
> 日期：2026-12-29
> 关联：[managed-cloud-design.md](managed-cloud-design.md)、[china-launch-plan.md](china-launch-plan.md)、[product-to-c.md](product-to-c.md)

本文档定义 Enpix 托管云的客户端协议。协议分为两条通道：

- **控制/媒体 API**：HTTPS + JSON + Bearer Token，负责账号、设备、vault/keystore、media、同步、配额、预签名签发。
- **对象传输**：客户端拿着服务端签发的短时预签名 URL 直连对象存储，网关不转发媒体字节。

E2E 加密规则不变：服务端只存密文与不透明元数据，不解密、不转码、不解析媒体。

## 1. 通用约定

- Base path：`/v1`
- 认证：`Authorization: Bearer <accessToken>`
- 请求/响应：`application/json`
- 错误格式：

```json
{
  "error": {
    "code": "quota_exceeded",
    "message": "storage quota exceeded",
    "requestId": "..."
  }
}
```

响应头包含 `X-Request-ID`；客户端重试时可在请求头传 `X-Request-ID`。

错误码：

| HTTP | code | 说明 |
|---|---|---|
| 400 | `invalid_request` | 请求体/参数错误 |
| 400 | `invalid_cursor` | sync cursor 非法或 vault 不匹配 |
| 401 | `unauthorized` | token 缺失/失效/设备被吊销 |
| 401 | `invalid_refresh_token` | refresh token 失效 |
| 403 | `dev_auth_disabled` | 非 dev 环境调用 dev 登录 |
| 403 | `quota_exceeded` | 写入超过配额 |
| 404 | `not_found` / `keystore_not_found` / `media_not_found` / `variant_not_found` | 资源不存在或不属于当前账号/vault |
| 409 | `keystore_version_conflict` | keystore `baseVersion` 过期 |
| 409 | `variant_exists` / `upload_not_active` / `upload_completed` / `upload_in_progress` / `invalid_state` | 状态冲突 |
| 410 | `upload_expired` | 上传会话过期 |
| 422 | `size_mismatch` | 对象实际大小与上传会话声明不一致 |
| 502 | `storage_error` | 对象存储调用失败 |

## 2. 认证、账号与设备

### 2.1 开发登录（M0）

```http
POST /v1/auth/dev
Content-Type: application/json

{
  "email": "alice@example.com",
  "name": "Alice",
  "device": { "name": "iPhone", "platform": "ios" }
}
```

响应：

```json
{
  "account": {
    "id": "...", "email": "alice@example.com", "name": "Alice",
    "region": "local", "plan": "free", "quotaBytes": 5368709120,
    "usedBytes": 0, "reservedBytes": 0, "vaultExists": true,
    "vaults": [{ "id": "...", "name": "Default", "createdAt": "..." }]
  },
  "device": { "id": "...", "name": "iPhone", "platform": "ios", "createdAt": "...", "lastSeenAt": "..." },
  "vault": { "id": "...", "name": "Default", "createdAt": "..." },
  "tokens": {
    "accessToken": "...", "refreshToken": "...",
    "accessExpiresAt": "...", "refreshExpiresAt": "..."
  }
}
```

- 同一 email 再次登录复用账号与默认 vault，新建 device/session；
- access/refresh token 为随机不透明字符串，服务端只存 SHA-256 hash；
- 仅 `ENPIX_ENV=dev` 可用（服务端默认 `production`，必须显式启用 dev）；正式手机号/Apple 登录后续以同响应结构接入。

### 2.2 刷新与退出

```http
POST /v1/auth/refresh
{ "refreshToken": "..." }
→ 200 { "tokens": { "accessToken": "...", "refreshToken": "...", "accessExpiresAt": "...", "refreshExpiresAt": "..." } }

POST /v1/auth/logout
Authorization: Bearer <accessToken>
→ 204
```

refresh token 轮换：旧 access/refresh 同时失效。

### 2.3 账号与设备

```http
GET    /v1/account          → 账号 + vault 列表
GET    /v1/account/usage    → { usedBytes, reservedBytes, trashBytes, quotaBytes, overQuota, plan }
DELETE /v1/account          → 202 { "status": "pending_deletion" }

GET    /v1/devices          → { "devices": [...] }
DELETE /v1/devices/{deviceId} → 204（吊销设备及该设备会话）
```

注销账号：立即吊销所有设备与会话；后台 job 删除该账号所有对象与 DB 记录。

## 3. Vault 与 keystore

一个账号创建时自动创建一个默认 vault。

```http
GET /v1/vaults → { "vaults": [{ "id": "...", "name": "Default", "createdAt": "..." }] }

GET /v1/vaults/{vaultId}/keystore
→ 200 {
    "version": 3,
    "vaultId": "...",
    "payloadBase64": "...",
    "updatedAt": "..."
  }
→ 404 keystore_not_found

PUT /v1/vaults/{vaultId}/keystore
{ "baseVersion": 3, "payloadBase64": "..." }
→ 200 { "version": 4, "updatedAt": "..." }
→ 409 keystore_version_conflict
```

- `baseVersion` 是乐观锁；首次创建传 0；
- payload 是客户端现有 `buildKeystorePayload` 字节的 base64，服务端不解析、不解密；
- 只追加版本，保留最近 10 版；
- 大小上限 `ENPIX_KEYSTORE_MAX_BYTES`（默认 64 KiB）。

## 4. Media 元数据与增量同步

### 4.1 创建 media

```http
POST /v1/vaults/{vaultId}/media
{
  "encryptedMeta": "<base64>",
  "clientRef": "可选幂等键"
}
→ 201 {
    "mediaId": "...",
    "version": 1,
    "status": "pending",
    "encryptedMeta": "...",
    "sizeBytes": 0,
    "variants": [],
    "createdAt": "...",
    "updatedAt": "..."
  }
```

- `encryptedMeta` 由客户端加密（文件名、时间、MIME 等），服务端原样存储；
- 相同 `clientRef` 重复请求返回 `200` 和同一 media，保证创建幂等；
- `pending` 状态的 media 不进入 sync；original variant 上传完成后变为 `active` 并写 change log。

### 4.2 增量同步

```http
GET /v1/vaults/{vaultId}/sync?cursor=<opaque>&limit=100
```

响应：

```json
{
  "vaultId": "...",
  "changes": [
    {
      "op": "upsert",
      "mediaId": "...",
      "version": 2,
      "status": "active",
      "encryptedMeta": "...",
      "sizeBytes": 123456,
      "variants": [
        { "variant": "original", "sizeBytes": 123456 }
      ],
      "createdAt": "...",
      "updatedAt": "..."
    },
    {
      "op": "delete",
      "mediaId": "...",
      "version": 6,
      "status": "deleted",
      "encryptedMeta": "",
      "sizeBytes": 0,
      "variants": [],
      "createdAt": "...",
      "updatedAt": "...",
      "deletedAt": "..."
    }
  ],
  "nextCursor": "...",
  "hasMore": false
}
```

- cursor 为不透明 base64 字符串，绑定 vaultId；
- 变更日志追加写入，按 `seq` 递增；
- `limit` 默认 100，最大 500；
- 首次同步从空 cursor 开始；当前实现回放全部变更日志，后续可加 snapshot 优化。

### 4.3 回收站与永久删除

```http
POST   /v1/vaults/{vaultId}/media/{mediaId}/trash   → 200 media snapshot（status=trashed, version+1, purgeAfter）
POST   /v1/vaults/{vaultId}/media/{mediaId}/restore → 200 media snapshot（status=active, version+1）
DELETE /v1/vaults/{vaultId}/media/{mediaId}         → 204
```

- 回收站是数据库状态，不复制/移动对象；30 天后后台 job 删除对象、释放配额并写 delete tombstone；
- 永久删除会先在事务中校验并标记 `deleting`（有 active 上传会话时返回 `upload_in_progress` 且不碰对象），再删除对象存储中的 variant 对象，最后事务删除 DB 记录、释放配额并写 delete tombstone；对象删除失败由后台 job 继续重试；
- 有 active 上传会话时禁止 trash/delete（`upload_in_progress`）。

## 5. 上传会话与预签名

### 5.1 创建上传会话

```http
POST /v1/vaults/{vaultId}/media/{mediaId}/uploads
{ "variant": "original|preview|thumb", "sizeBytes": 123456 }
→ 201 {
    "uploadId": "...",
    "partSize": 8388608,
    "partCount": 15,
    "expiresAt": "..."
  }
```

- 服务端先向对象存储 `CreateMultipartUpload`，再在事务中预占配额：
  `used_bytes + reserved_bytes + sizeBytes <= quota_bytes`；
- 超配额返回 `403 quota_exceeded`，并尽力 abort 已创建的 multipart；
- 每个 `(mediaId, variant)` 只允许一个已存在 variant；重复返回 `409 variant_exists`；
- 对象 key 由服务端生成：`accounts/{accountId}/vaults/{vaultId}/media/{mediaId}/{variant}/{uploadId}`。

### 5.2 获取分片预签名 URL

```http
POST /v1/vaults/{vaultId}/uploads/{uploadId}/part-urls
{ "partNumbers": [1, 2, 3] }
→ 200 {
    "urls": [
      { "partNumber": 1, "url": "https://...", "expiresAt": "..." }
    ]
  }
```

- 单次最多 `ENPIX_MAX_PRESIGN_PARTS`（默认 64）个分片；
- URL 有效期取 `ENPIX_PRESIGN_TTL` 与上传会话过期时间的较小值；
- 客户端直接 `PUT` 分片字节到 URL，并记录响应 `ETag`。

### 5.3 完成上传

```http
POST /v1/vaults/{vaultId}/uploads/{uploadId}/complete
{
  "parts": [
    { "partNumber": 1, "etag": "\"...\"" },
    { "partNumber": 2, "etag": "\"...\"" }
  ]
}
→ 200 media snapshot
```

流程：

1. 校验 parts 恰好覆盖 `1..partCount`；
2. 服务端 `CompleteMultipartUpload`；
3. 服务端 `HeadObject` 校验实际大小必须等于 `sizeBytes`；
   - 不一致：删除已合并对象、释放预占配额、返回 `422 size_mismatch`；
4. 事务写入 `media_variants`、把 reserved 转成 used、更新 media（pending→active）、写 upsert change；
5. 已完成的 same upload 重复 complete 返回当前 media（幂等）。

### 5.4 中止上传

```http
DELETE /v1/vaults/{vaultId}/uploads/{uploadId}
→ 204
```

- active：abort 对象存储 multipart，状态置 aborted，释放 reserved；
- aborted：幂等返回 204；
- completed：409 `upload_completed`；
- 过期会话由后台 job abort 并释放配额（`status=expired`）。

## 6. 下载 URL

```http
POST /v1/vaults/{vaultId}/urls
{
  "items": [
    { "mediaId": "...", "variant": "thumb" },
    { "mediaId": "...", "variant": "original" }
  ]
}
→ 200 {
    "urls": [
      { "mediaId": "...", "variant": "thumb", "url": "https://...", "expiresAt": "..." }
    ]
  }
```

- 单次 1..100 项；
- variant 仅支持 `original / preview / thumb`；
- 不存在返回 `404 media_not_found` / `variant_not_found`；
- 预签名 GET URL 短时有效；后续接 CDN 时只替换 URL 生成器。

## 7. 配额规则

- `used_bytes`：所有未永久删除 variant 大小总和（active + trashed）；
- `reserved_bytes`：进行中的上传会话预占；
- 写配额检查：`used + reserved + new <= quota`，事务内条件更新，并发安全；
- 读/删除/恢复不受配额限制；
- 回收站仍计入 `used` 与 `trashBytes`，到期清理或永久删除后释放。

## 8. 存储与加密边界

- 服务端可见：账号、设备、对象 key/大小/版本、时间、数量、密文元数据、当前 key 布局中的随机 ID；
- 服务端不可见：照片内容、文件名、缩略图、加密密码、MK；
- 对象存储 bucket 私有，客户端只拿短时预签名 URL，不接触后端凭证；
- 当前对象 ID 由服务端生成随机 UUID，不使用内容哈希；
- 大文件/视频后续可引入客户端分块 AEAD 容器；网关只透传密文对象。

## 9. 本地实现说明

- 代码：`server/`（`cmd/enpixd`、`cmd/enpixctl`、`internal/{config,store,storage,httpapi,jobs,testutil}`）
- M0 本地 DB 使用 SQLite；数据访问集中在 `internal/store`，后续可换 Postgres；
- 对象存储 adapter 先实现 S3 API（MinIO/R2/AWS），OSS/COS adapter 后续补齐；
- 冒烟：`cd server && make smoke`（需要运行中的 `enpixd` 与 MinIO）。
