# Enpix Media Protocol Gateway (`enpixd`)

托管云 M0 网关：实现 [Enpix Media Protocol v1](../docs/enpix-media-protocol.md) 的控制面、同步、上传/下载预签名、配额和清理任务。

## 当前范围

- `enpixd`：Go HTTP 网关（Go 1.22）
- 本地存储：SQLite（`modernc.org/sqlite`，纯 Go；生产 Postgres 适配留作后续）
- 对象存储：S3 兼容后端（本地 MinIO；后续 OSS/COS/R2 adapter）
- 认证：dev 登录（`ENPIX_ENV=dev`）；手机号/Apple 登录后续接入
- 媒体字节：客户端直连对象存储预签名 URL，不经过网关
- 后台任务：上传过期 abort、回收站到期清理、注销账号对象清理
- 配套 CLI：`enpixctl smoke` 端到端冒烟

## 本地启动

前置：

- Go 1.22+
- 本地 MinIO 运行在 `http://localhost:9000`
- 创建一个 bucket（例如 `enpix`）：

```bash
mc alias set local http://localhost:9000 minioadmin minioadmin
mc mb -p local/enpix
```

启动网关：

```bash
cd server
export ENPIX_ENV=dev
export ENPIX_LISTEN=127.0.0.1:8080
export ENPIX_DB_PATH=/tmp/enpix.db
export ENPIX_S3_ENDPOINT=http://localhost:9000
export ENPIX_S3_PUBLIC_ENDPOINT=http://localhost:9000
export ENPIX_S3_BUCKET=enpix
export ENPIX_S3_REGION=us-east-1
export ENPIX_S3_ACCESS_KEY=minioadmin
export ENPIX_S3_SECRET_KEY=minioadmin
make run
```

另开终端跑冒烟：

```bash
cd server
make smoke
```

> macOS + Go 1.22 在此环境下直接执行默认 cgo/外部链接二进制可能被 dyld 拒绝；Makefile 统一使用 `CGO_ENABLED=0`。Linux 生产构建也可用同一设置（SQLite 为纯 Go）。

## 测试

```bash
cd server
make test              # 单元/HTTP/存储 fake/job 测试
make test-integration  # 需要 MinIO 和 ENPIX_S3_* 环境变量
```

真实 MinIO 集成测试会创建/删除 `ENPIX_S3_BUCKET`（默认 `enpix-managed-test`）下的临时对象。

## 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `ENPIX_ENV` | `production` | 默认生产模式；本地开发显式设 `dev` 才开启 dev 登录 |
| `ENPIX_LISTEN` | `:8080` | 监听地址 |
| `ENPIX_DB_PATH` | `enpix.db` | SQLite 文件 |
| `ENPIX_REGION` / `ENPIX_PLAN` | `local` / `free` | 账号默认 region/plan |
| `ENPIX_QUOTA_BYTES` | 5GiB | 免费额度 |
| `ENPIX_ACCESS_TOKEN_TTL` | `1h` | access token 有效期 |
| `ENPIX_REFRESH_TOKEN_TTL` | `720h` | refresh token 有效期 |
| `ENPIX_PRESIGN_TTL` | `15m` | 预签名 URL 有效期 |
| `ENPIX_UPLOAD_TTL` | `24h` | 上传会话有效期 |
| `ENPIX_TRASH_RETENTION` | `720h` | 回收站保留期 |
| `ENPIX_JOB_INTERVAL` | `1m` | 后台 job 间隔 |
| `ENPIX_PART_SIZE` | `8MiB` | 上传分片大小 |
| `ENPIX_MAX_UPLOAD_BYTES` | `5GiB` | 单对象上限 |
| `ENPIX_MAX_PARTS` | `10000` | 单对象最大分片数 |
| `ENPIX_MAX_PRESIGN_PARTS` | `64` | 单次 part-urls 请求上限 |
| `ENPIX_KEYSTORE_MAX_BYTES` | `65536` | keystore / encryptedMeta 上限 |
| `ENPIX_S3_ENDPOINT` | `http://localhost:9000` | 网关访问对象存储的 endpoint |
| `ENPIX_S3_PUBLIC_ENDPOINT` | 同 endpoint | 生成预签名 URL 的客户端可达 endpoint |
| `ENPIX_S3_BUCKET` | `enpix` | 后端私有 bucket |
| `ENPIX_S3_REGION` | `us-east-1` | S3 签名 region |
| `ENPIX_S3_ACCESS_KEY` / `ENPIX_S3_SECRET_KEY` | 必填 | 后端存储凭证，不写入源码 |

## 关键约束

- 服务端只存密文与不透明元数据；`encryptedMeta` / keystore `payloadBase64` 原样存储。
- 对象 key 由服务端生成：`accounts/{accountId}/vaults/{vaultId}/media/{mediaId}/{variant}/{uploadId}`。
- 配额：`used_bytes + reserved_bytes + new_size <= quota_bytes`；超限 `403 quota_exceeded`。
- 回收站是数据库状态（`trashed`），到期 job 删除对象并释放配额。
- 注销账号：立即吊销会话/设备，后台 job 删除对象并级联清理 DB 记录。
- 当前 M0 无真实短信/Apple 登录、无支付、无 CDN；这些属于后续阶段。
