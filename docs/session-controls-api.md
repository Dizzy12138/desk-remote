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
