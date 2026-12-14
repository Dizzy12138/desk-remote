# 1.0.1 直连会话与文件传输

所有会话接口要求有效凭据和对应的会话权限。控制端使用 controller key，被控端使用设备凭据。

## 直连要求

- 只有 `capabilities.directOnly=true`、`capabilities.relayAllowed=false` 和 `stream.directOnly=true` 才能开始桌面串流。控制端在配对和打开播放器前检查对端的实际 UDP 连接，串流中继续复核。被控端核对 `activeSession.controllerAddress` 和 `directOnly`。
- `POST /v1/sessions/:id/stream` 支持 direct 和 local。报告 relay 会撤销当前租约，并返回 409 `DIRECT_REQUIRED`。兼容字段 `stream.relay` 为不可用的零值占位。
- 原剪贴板、文件上传下载、断点中转和请求中继接口统一返回 410 `RELAY_DISABLED`。服务器不接收文件内容。文件信令仍包含文件名、字节数、SHA-256、文件 ID、方向和传输阶段。
- `PUT /v1/sessions/:id/controls` 可清除旧会话的控制标记。启用隐私屏或键鼠屏蔽返回 403 `PRIVACY_SCREEN_DISABLED`。开启断开锁屏或调用 `POST /v1/sessions/:id/lock` 返回 403 `REMOTE_LOCK_DISABLED`。

### 被控端事件流结束

- 设备被删除或停用后，`/v1/host/events` 会发送 `ended` 事件后关闭，内容为 `{ type, code: 'DEVICE_UNAUTHORIZED', status: 401, message }`。
- 客户端收到后应停止重连，并提示重新登记。

## 移动端后台保持

- `PATCH /v1/sessions/:id` 可带请求体 `{ "holdSeconds": 45–600 }`。服务端把租约延长到当前时间加上 `holdSeconds`，之后的普通续期不会把它缩短。
- 移动控制端切到 Moonlight、进入后台前调用一次，避免系统挂起应用后会话过期。

## 移动端配对

- 移动版 Moonlight 会自己生成 PIN。
- 控制端调用 `PUT /v1/sessions/:id/pairing-pin`，请求体 `{ "pin": "1234" }`。
- 服务端更新配对任务，并向被控端推送 `type: 'pairing-pin'`。
- 被控端快照中的 `pairingJob.pin` 变为新值后，必须用新 PIN 再次接受配对：去重键为租约加 PIN，不能只用租约。
- 没有待完成的配对时返回 409 `PAIRING_NOT_PENDING`。

## 会话文件仅通过 WireGuard 直连传输

### 发现

- 被控端在心跳中上报 `p2pFilePort: 47900`，表示已在自己的网状网络地址上监听该 TCP 端口。目前只接受 47900；不支持时不上报或上报 `null`。ACL 只放行控制端 → 被控端。
- 控制端：`POST /v1/devices/:id/session` 和 `GET /v1/sessions/:id` 的活跃会话里带 `p2p: { address, port, token }`。为 `null` 表示不可直连（组织禁止文件传输、被控端未监听或尚无网状网络地址），此时无法传文件。
- 被控端：本机快照 `activeSession.transfer: { token, maxFileTransferMb }`。`token` 与控制端拿到的是同一个，每次会话重新生成；为 `null` 时拒绝所有直连请求。

### 被控端直连接口（`http://<address>:47900`）

所有请求都带 `Authorization: Bearer <token>`。被控端用常量时间比较校验当前活跃会话的 token，不匹配返回 401；没有活跃会话或 `transfer` 为 `null` 时返回 403。只监听网状网络地址（当前桌面端使用 100.64.0.0/10 的 IPv4 地址），不监听 0.0.0.0。

| 方法和路径 | 说明 |
| --- | --- |
| `GET /v1/p2p/ping` | 连通性探测，返回 `{"ok":true}`。控制端用 2 秒超时探测，失败终止本次传输。 |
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
- 收到全部字节后校验 SHA-256。不一致时返回 422 并删除临时文件。一致时保存到下载目录，返回 `{ complete: true, sha256 }`。
- 请求中途断开时保留 `.part` 文件，供 `HEAD` 和续传使用。会话结束时删除未完成的文件。

`GET` 的响应头：`Content-Length`、`X-Desk-SHA256`，以及 `Content-Disposition: attachment; filename*=UTF-8''<名称>`。只提供本次会话中被控端“提供”过的文件，其它 `fileId` 返回 404。

### 服务端记账接口

- `POST /v1/sessions/:id/p2p-files`
  - 请求体：`{ fileId, name, size, sha256, stage }`。
  - `stage: 'offered'`：仅被控端调用。被控端准备好一个文件后调用，控制端事件流收到 `update` 事件 `{ type: 'file-offered', fileId, name, size, sha256, direction: 'host-to-controller', via: 'p2p' }`。
  - `stage: 'delivered'`：接收方在校验通过后调用。服务端写入审计（`session.file-transfer`，`via: 'p2p'`），并通知发送方（被控端事件流 `update` 的 `type: 'file-delivered'`；控制端事件流同名事件）。
  - 组织禁止文件传输时返回 403，超过上限时返回 413 `FILE_TOO_LARGE`。
