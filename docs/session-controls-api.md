# 会话控制、断点续传与移动端配对接口

所有接口都要求 `Authorization: Bearer <凭据>`。控制端使用 controller key，被控端使用设备 credential。

## 会话控制（仅控制端）

- `PUT /v1/sessions/:id/controls`
  - 请求体：`{ privacyScreen?, blockInput?, lockOnEnd? }`，均为布尔值，至少一项。
  - 与已有设置合并，返回 `{ ok, controls }`。
  - 被控端收到 SSE 事件 `update`，`type: 'controls-changed'`，其中 `controls` 为完整的三项。
  - 被控端快照 `localDevice.activeSession.controls` 始终带完整三项，断线重连后据此恢复状态。
  - 组织策略关闭时返回 403：
    - 打开隐私屏或屏蔽输入：`PRIVACY_SCREEN_DISABLED`。
    - 打开 `lockOnEnd`：`REMOTE_LOCK_DISABLED`。
    - 关闭任何一项总是允许。
- `POST /v1/sessions/:id/lock`：立即锁定被控端。被控端收到 `type: 'lock-requested'`。
- `GET /v1/sessions/:id`：返回 `controls`、`streamPath` 和 `capabilities`。`capabilities` 中有：
  - `privacyScreen`、`remoteLock`：组织是否允许；
  - `resumableUpload: true`：服务端支持断点续传。

### 被控端事件流结束

- 设备被删除或停用后，`/v1/host/events` 会发送 `ended` 事件后关闭，内容为 `{ type, code: 'DEVICE_UNAUTHORIZED', status: 401, message }`。
- 客户端收到后应停止重连，并提示重新登记。

### 被控端行为约定

- `privacyScreen = true`：本地显示器显示黑屏遮罩，遮罩不出现在采集画面中，远端看到的是真实桌面。
- `blockInput = true`：丢弃本机物理键鼠输入，保留注入输入（即 Sunshine 转发的远端输入）。
- 会话结束时（`activeSession` 从有变无，无论释放、过期还是断开）：
  - 必须撤销遮罩和输入屏蔽；
  - 若上一次的 `controls.lockOnEnd` 为 true，则锁屏。
- 收到 `lock-requested` 时立即锁屏。

## 移动端后台保持

- `PATCH /v1/sessions/:id` 可带请求体 `{ "holdSeconds": 45–600 }`。服务端把租约延长到当前时间加上 `holdSeconds`，之后的普通续期不会把它缩短。
- 移动控制端切到 Moonlight、进入后台前调用一次，避免系统挂起应用后会话过期。

## 移动端配对

- 移动版 Moonlight 会自己生成 PIN。
- 控制端调用 `PUT /v1/sessions/:id/pairing-pin`，请求体 `{ "pin": "1234" }`。
- 服务端更新配对任务，并向被控端推送 `type: 'pairing-pin'`。
- 被控端快照中的 `pairingJob.pin` 变为新值后，必须用新 PIN 再次接受配对：去重键为租约加 PIN，不能只用租约。
- 没有待完成的配对时返回 409 `PAIRING_NOT_PENDING`。

## 传输路径上报与会话中自适应

- `POST /v1/sessions/:id/stream`
  - 请求体：`{ path: 'direct'|'relay'|'local', tier?, latencyMs?, quality? }`。
  - 返回 `{ ok, path, profile, stream }`。`profile` 是该路径下推荐的档位：`{ tier, width, height, fps, codec, bitrateKbps }`。
- 客户端应在会话中每 15 秒左右探测一次路径（`tailscale ping`）：
  - 路径变化时，或推荐档位与当前运行档位不同时，上报并以新参数重启 Moonlight。
  - 需要连续两次探测结果一致才切换，避免来回抖动。

## 断点续传（大文件）

1. `POST /v1/sessions/:id/uploads`
   - 请求体：`{ name, size, sha256 }`。
   - 返回 `{ id, offset: 0, chunkLimit }`。
   - 文件超过组织上限时返回 413 `FILE_TOO_LARGE`。组织上限最高 100 GB。
2. `PUT /v1/sessions/:id/uploads/:uploadId`
   - 请求头：`Content-Type: application/octet-stream`，`X-Desk-Offset: <当前偏移>`。
   - 请求体是分片，不超过 `chunkLimit`（64 MiB），建议 8 MiB。
   - 返回 `{ offset, complete }`。
   - 最后一个分片会校验整个文件的 SHA-256，并发布为普通会话文件（`complete: true` 时附带 `id`、`sha256` 等）。对方收到 `file-transferred` 事件。
   - 偏移不一致时返回 409，响应体为 `{ code: 'UPLOAD_OFFSET_MISMATCH', offset }`，按返回的 `offset` 继续。
   - 中途断开时，已写入的字节会保留。
3. `GET /v1/sessions/:id/uploads/:uploadId`：查询已接收的 `offset`，用于网络恢复后续传。
4. `DELETE /v1/sessions/:id/uploads/:uploadId`：放弃上传。
5. 下载：`GET /v1/sessions/:id/files/:fileId` 支持 `Range: bytes=<已下载>-`，返回 206 和 `Content-Range`。客户端写入 `.part` 文件，完成后校验 `X-Desk-SHA256` 再改名。

只有创建者本人能续传自己的上传任务。会话结束后，上传任务和文件一并清理。

## 点对点文件传输（优先）与服务端中转（兜底）

会话文件优先在控制端和被控端之间直连传输。数据走 Tailscale/WireGuard 网状网络，已加密，不经过服务端。直连失败或中途波动时，回退到上面的服务端中转（断点续传）。服务端多副本部署时，中转请求落到哪个副本都可以：副本会把请求在集群内部转发给存有该文件的副本（`DESK_SPOOL_NODE`，见部署清单）。

### 发现

- 被控端在心跳中上报 `p2pFilePort: 47900`，表示已在自己的网状网络地址上监听该 TCP 端口。目前只接受 47900；不支持时不上报或上报 `null`。ACL 只放行控制端 → 被控端。
- 控制端：`POST /v1/devices/:id/session` 和 `GET /v1/sessions/:id` 的活跃会话里带 `p2p: { address, port, token }`。为 `null` 表示不可直连（组织禁止文件传输、被控端未监听或尚无网状网络地址），只能走中转。
- 被控端：本机快照 `activeSession.transfer: { token, maxFileTransferMb }`。`token` 与控制端拿到的是同一个，每次会话重新生成；为 `null` 时拒绝所有直连请求。

### 被控端直连接口（`http://<address>:47900`）

所有请求都带 `Authorization: Bearer <token>`。被控端用常量时间比较校验当前活跃会话的 token，不匹配返回 401；没有活跃会话或 `transfer` 为 `null` 时返回 403。只监听网状网络地址（100.64.0.0/10 或 fd7a:115c:a1e0::/48），不监听 0.0.0.0。

| 方法和路径 | 说明 |
| --- | --- |
| `GET /v1/p2p/ping` | 连通性探测，返回 `{"ok":true}`。控制端用 2 秒超时探测，失败直接走中转。 |
| `HEAD /v1/p2p/files/:fileId` | 查询控制端 → 被控端上传已接收的字节数，结果在响应头 `X-Desk-Offset` 中；没有记录时为 0。 |
| `PUT /v1/p2p/files/:fileId` | 控制端 → 被控端上传。`fileId` 由控制端生成（UUID）。 |
| `GET /v1/p2p/files/:fileId` | 被控端 → 控制端下载被控端提供的文件，支持 `Range: bytes=<n>-`，返回 206 和 `Content-Range`。 |

`PUT` 的请求头：

- `X-Desk-File-Name`：文件名，UTF-8 百分号编码，只取文件名部分。
- `X-Desk-File-Size`：总字节数。
- `X-Desk-File-Sha256`：整个文件的 SHA-256（小写十六进制）。
- `X-Desk-Offset`：本次请求体的起始偏移。
- 请求体是从该偏移到文件末尾的字节（流式发送）。

`PUT` 的处理规则：

- 偏移与已接收字节数不一致时返回 409 `{ code: 'UPLOAD_OFFSET_MISMATCH', offset }`。
- 总大小超过 `maxFileTransferMb` 时返回 413。
- 收到全部字节后校验 SHA-256。不一致时返回 422 并删除临时文件。一致时按中转文件的相同规则保存到下载目录，返回 `{ complete: true, sha256 }`。
- 请求中途断开时保留 `.part` 文件，供 `HEAD` 和续传使用。会话结束时删除未完成的文件。

`GET` 的响应头：`Content-Length`、`X-Desk-SHA256`，以及 `Content-Disposition: attachment; filename*=UTF-8''<名称>`。只提供本次会话中被控端“提供”过的文件，其它 `fileId` 返回 404。

### 服务端记账接口

- `POST /v1/sessions/:id/p2p-files`
  - 请求体：`{ fileId, name, size, sha256, stage }`。
  - `stage: 'offered'`：仅被控端调用。被控端准备好一个文件后调用，控制端事件流收到 `update` 事件 `{ type: 'file-offered', fileId, name, size, sha256, direction: 'host-to-controller', via: 'p2p' }`。
  - `stage: 'delivered'`：接收方在校验通过后调用。服务端写入审计（`session.file-transfer`，`via: 'p2p'`），并通知发送方（被控端事件流 `update` 的 `type: 'file-delivered'`；控制端事件流同名事件）。
  - 组织禁止文件传输时返回 403，超过上限时返回 413 `FILE_TOO_LARGE`。
- `POST /v1/sessions/:id/p2p-files/:fileId/relay`：仅控制端调用。表示无法直连下载某个已提供的文件，被控端事件流收到 `update` 事件 `{ type: 'file-relay-requested', lease, fileId }`。被控端收到后，用断点续传接口通过服务端上传同一个文件，完成后控制端照常收到 `file-transferred`。

### 回退规则

- 控制端 → 被控端：
  1. `p2p` 为 `null` 或探测失败时，直接走中转。
  2. 直连中途失败时，先 `HEAD` 查询偏移，再续传，最多重试 2 次（间隔 1 秒、3 秒）。
  3. 仍然失败时改走中转上传，从头开始，因为两条路径的偏移不共享。
  4. 走中转时被控端不调用 `delivered`，服务端照常记录中转审计。
- 被控端 → 控制端：
  1. 被控端在会话的 `transfer` 不为 `null` 且本机监听正常时，调用 `offered`，否则直接走中转上传。
  2. 控制端收到 `file-offered` 后从被控端 `GET` 下载，支持续传。
  3. 探测失败或重试 2 次后仍然失败时，调用 `/relay`。
  4. 被控端为提供的文件至少保留到会话结束。
- 同一个文件只算一次传输：直连成功只写 `delivered`；走中转只写中转记录。
