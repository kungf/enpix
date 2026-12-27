# BYO S3 配置与最小权限策略

本文档对应 T4：支持的存储商预设、path-style / virtual-hosted 寻址切换、连接诊断、以及更换 Bucket/Endpoint 时的恢复密钥（keystore）保护。

## 1. 支持的预设

预设来自 `assets/presets/s3_providers.json`，在 onboarding 和设置页的“存储服务商预设”下拉框中可选；其他 S3 兼容服务选“自定义 / 其他 S3 兼容”手动填写。

| 服务商 | S3 兼容 Endpoint 模板 | 默认 Region | 默认寻址 |
|---|---|---|---|
| MinIO（自托管） | `http://localhost:9000`（可改为实际地址，远程建议 HTTPS） | `us-east-1` | path-style |
| Amazon S3 | `https://s3.{region}.amazonaws.com` | `us-east-1` | virtual-hosted |
| 阿里云 OSS | `https://s3.oss-{region}.aliyuncs.com` | `cn-hangzhou` | virtual-hosted |
| 腾讯云 COS | `https://cos.{region}.myqcloud.com` | `ap-guangzhou` | virtual-hosted |
| 火山引擎 TOS（火山云） | `https://tos-s3-{region}.volces.com` | `cn-beijing` | virtual-hosted |

修改 Region 时，如果 Endpoint 仍是按预设模板自动生成的，会自动同步替换其中的 `{region}`；手动改过 Endpoint 后不会被覆盖。

### 各服务商注意事项

- **Amazon S3**：Region 必须与 Bucket 所在区域一致；Bucket 名全局唯一且 DNS 兼容。
- **阿里云 OSS**：需要在阿里云开通 OSS 的 **S3 兼容模式**（以阿里云控制台/工单为准），使用 OSS 的 RAM AccessKey 和地域 ID（如 `cn-hangzhou`），Endpoint 使用 `s3.oss-{region}.aliyuncs.com` 形式。另需注意：2025-03-20 之后新开通的中国内地 Bucket，其默认公网域名不能用于数据类 API，需要绑定自定义域名和 HTTPS 证书；该限制可能影响实际可用性，配置后请先运行连接诊断。
- **腾讯云 COS**：Bucket 名称需使用完整格式 `<BucketName-APPID>`（例如 `example-1250000000`）；Region 填地域代码（如 `ap-guangzhou`）；2024-01-01 之后新建的 Bucket 不支持 path-style 域名，必须使用 virtual-hosted（预设已默认关闭 path-style）。
- **火山引擎 TOS（火山云）**：必须使用带 `tos-s3-` 前缀的 S3 兼容域名（如 `https://tos-s3-cn-beijing.volces.com`），不能用控制台里的原生 `tos-...` 域名；Region 与 Endpoint 中的地域必须一致（如 `cn-beijing`）；仅支持 virtual-hosted，不支持 path-style。
- **MinIO**：本地开发可填 `http://localhost:9000`；远程部署建议使用 HTTPS 并确认 TLS 证书有效。预设默认 path-style。

## 2. 应用需要的权限

Enpix 只会访问你指定的 Bucket（不会创建/删除 Bucket）。至少需要：

- **Bucket 级**：`HEAD Bucket`（需要 Bucket 范围的 `ListBucket` 权限），以及 `ListObjectsV2`（列举对象；Enpix 的列表请求只使用 `prefix=enpix/`，连接诊断只列举 `max-keys=1` 的 `enpix/` 前缀）。
  - 说明：AWS/S3 兼容服务通常要求 `HeadBucket` 拥有 Bucket 级 `ListBucket`，无法仅用 `s3:prefix` 条件替代；Enpix 自身不会列举 `enpix/` 之外的对象。
- **对象级**（`enpix/*`）：
  - `PutObject`、`GetObject`、`DeleteObject`
  - `HeadObject`
  - Multipart：初始化、上传分片、完成分片、中止分片、列举分片（大文件自动分片；中止用于失败/取消清理）
- **恢复密钥**（同样位于 `enpix/` 下）：`enpix/.sys/keystore` 和 `enpix/.sys/WARNING` 的读写。
- 上传校验还会对刚上传的对象执行 HEAD 和流式 GET 回读，同样依赖 `GetObject` / `HeadObject` 权限。

不要求 `DeleteBucket` 或跨 Bucket 权限；对象读写（`GetObject` / `PutObject` / `DeleteObject`）仅限 `enpix/*` 前缀。

### Amazon S3（IAM Policy 示例）

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:ListBucket", "s3:GetBucketLocation"],
      "Resource": "arn:aws:s3:::YOUR_BUCKET"
    },
    {
      "Effect": "Allow",
      "Action": [
        "s3:GetObject",
        "s3:PutObject",
        "s3:DeleteObject",
        "s3:AbortMultipartUpload",
        "s3:ListMultipartUploadParts"
      ],
      "Resource": "arn:aws:s3:::YOUR_BUCKET/enpix/*"
    }
  ]
}
```

### MinIO（IAM Policy 示例）

MinIO 支持 S3 风格策略，可用 `mc admin policy create` 绑定到专用用户：

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:ListBucket", "s3:GetBucketLocation"],
      "Resource": "arn:aws:s3:::YOUR_BUCKET"
    },
    {
      "Effect": "Allow",
      "Action": [
        "s3:GetObject",
        "s3:PutObject",
        "s3:DeleteObject",
        "s3:AbortMultipartUpload",
        "s3:ListMultipartUploadParts"
      ],
      "Resource": "arn:aws:s3:::YOUR_BUCKET/enpix/*"
    }
  ]
}
```

### 阿里云 OSS（RAM 自定义策略示例）

```json
{
  "Version": "1",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["oss:GetBucketInfo", "oss:ListObjects"],
      "Resource": ["acs:oss:*:*:YOUR_BUCKET"]
    },
    {
      "Effect": "Allow",
      "Action": [
        "oss:GetObject",
        "oss:PutObject",
        "oss:DeleteObject",
        "oss:AbortMultipartUpload",
        "oss:ListParts"
      ],
      "Resource": ["acs:oss:*:*:YOUR_BUCKET/enpix/*"]
    }
  ]
}
```

> 在 OSS S3 兼容模式下，`HeadBucket` 通常映射到 `GetBucketInfo`，仅授予 `oss:HeadBucket` 可能返回 403。策略动作名以阿里云 RAM 策略编辑器为准。

### 腾讯云 COS（CAM 策略要点）

需要授予目标 Bucket：
- 列举（`cos:GetBucket` / 控制台“列出存储桶/对象”对应权限）
- `cos:GetObject`、`cos:PutObject`、`cos:DeleteObject`
- 分片：`cos:AbortMultipartUpload`、分片列举/上传权限（`cos:ListParts` 等，控制台名称可能略有差异）
- 资源范围限定为 `qcs::cos:<region>:uid/<APPID>:YOUR_BUCKET/enpix/*` 与 Bucket 本身

Bucket 名称必须带 APPID，例如 `example-1250000000`；Endpoint 使用 `https://cos.<region>.myqcloud.com`。

### 火山引擎 TOS（IAM 策略要点）

在火山引擎 IAM 中为专用子用户/角色授予目标 Bucket：
- 列举对象（`tos:ListBucket` 类操作）
- `tos:GetObject`、`tos:PutObject`、`tos:DeleteObject`
- 分片上传与中止（`tos:AbortMultipartUpload` 等，动作名以 IAM 策略编辑器为准）

Endpoint 使用 `https://tos-s3-<region>.volces.com`，Region 填 `cn-beijing` 等地域 ID；不要用原生 `tos-<region>.volces.com` 域名。

## 3. 寻址风格（Path-style / Virtual-hosted）

- **Path-style**：请求 `https://endpoint/bucket/key`，Host 为 Endpoint 主机。MinIO 及部分自托管服务默认使用。
- **Virtual-hosted**：请求 `https://bucket.endpoint/key`，Host 自动变为 `bucket.endpoint`，签名 Host 与路径保持一致。Amazon S3、阿里云 OSS、腾讯云 COS（新桶）、火山引擎 TOS 默认使用。
- 在 onboarding 和设置页都可以通过“Path-style 访问”开关手动切换；预设会填入推荐值。
- 选中“自定义”时可连接任何 S3 兼容服务，手动填写 Endpoint/Region 并选择寻址风格。

## 4. 连接诊断

设置页“测试连接”/onboarding“测试并继续”会逐项执行并显示结果：

1. `HEAD Bucket 连接`
2. `LIST 列出对象`
3. `PUT 上传对象`（写入 `enpix/.sys/.connection-test-<随机后缀>`，每次测试使用新后缀）
4. `HEAD 查询对象`
5. `GET 读取对象`（校验读回内容与写入一致）
6. `DELETE 删除对象`（清理测试对象）
7. `Multipart 初始化/上传分片/中止`（写入 `enpix/.sys/.connection-test-multipart-<随机后缀>` 并中止清理）

基础连接失败时，后续依赖检查会标记为“未执行”；其他失败项会分别显示原因（如 `权限不足（HTTP 403）`），不会在第一个失败处直接中断。全部通过才返回“连接成功，权限正常”。

## 5. 更换 Bucket / Endpoint 的 keystore 迁移保护

恢复密钥位于 `enpix/.sys/keystore`。更换 Bucket 或 Endpoint 后，应用会读取的 keystore 位置也会变化，因此设置页与 onboarding 保存前都会：

1. 对比已保存的 Endpoint/Bucket，确认是否真的切换目标；
2. **无论是否首次配置或是否切换目标**，都探测目标存储中是否已有 `enpix/.sys/keystore`，并读取其内容与本地恢复密钥比较身份（`vault_id`，旧格式回退比较 `salt` + `wrapped_master_key`）；
3. 当目标存储探测失败（网络/权限/Bucket 不存在）时**阻止保存**并提示检查配置；
4. 区分三种 keystore 状态：
   - **同一加密空间**（`vault_id` 或密钥材料一致）：允许保存/切换，清除覆盖保护标记，并同步最新恢复密钥；
   - **其他加密空间的恢复密钥** + 本机已有加密材料：**阻止保存**，避免把用本机主密钥加密的照片上传到无法恢复的 Bucket；提示更换存储或先使用“从云端恢复”；
   - **新存储已有恢复密钥但本机尚无加密材料**（例如新设备连接已有备份）：允许保存配置以便随后“从云端恢复”，但会持久化覆盖保护标记，禁止自动上传本机新生成的恢复密钥覆盖远端；恢复成功后自动清除标记；
5. 本机有恢复密钥且新存储为空时，保存后自动迁移恢复密钥；迁移使用 `If-None-Match: *` 条件写，防止与另一台设备并发上传时互相覆盖；条件写失败会设置覆盖保护标记并提示未自动覆盖；
6. 覆盖保护标记会在写入新 Endpoint/Bucket **之前**持久化，写入失败时回滚，避免进程中断留下“新目标已保存但保护未开启”的窗口；
7. 切换目标前弹出确认对话框，说明原存储文件不会删除、keystore 状态与迁移/保护行为；
8. 启动时重试 pending keystore 上传会先读取远端 keystore 校验身份，不一致时拒绝覆盖。

## 6. 实测与兼容性边界

- 本仓库的自动化测试覆盖：预设加载/填充、Region 模板联动、path-style 与 virtual-hosted 请求 Host/路径/签名、保留字符/不透明 token（`+` `/` `=` `#` `?`）的 RFC 3986 编码、IPv6 path-style、逐项连接诊断（含失败与跳过）、换桶确认/取消/自动迁移/探测失败阻断、同空间/其他加密空间 keystore 识别与覆盖保护。
- 本地 MinIO 已做真实网络集成验证：7 项诊断全部通过（`head_bucket/list/put/head_object/get/delete/multipart`），iOS 模拟器上也运行了同一套诊断测试。
- path-style 与 virtual-hosted 两种寻址都在本地 MinIO（virtual-hosted 需 `MINIO_DOMAIN=localhost`）上通过 7 项诊断；同时修复了 `?uploads` 空值查询参数的 SigV4 规范化问题。
- 阿里云 OSS、腾讯云 COS、火山引擎 TOS 的 Endpoint/Region/寻址风格按各自官方 S3 兼容文档配置；当前没有真实账号做端到端验证，首次使用前请先在设置页运行“测试连接”，并根据上面各服务商注意事项确认 S3 兼容模式/自定义域名/APPID 等前置条件。
