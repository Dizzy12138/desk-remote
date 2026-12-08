/**
 * API errors carry a stable machine-readable `code` alongside a human-readable message.
 * Clients should branch and localize on `code`; `message` remains for older clients that display it directly.
 */
export class DeskError extends Error {
  constructor(status, code, message, extra = undefined) {
    super(message);
    this.status = status;
    this.code = code;
    this.extra = extra;
  }

  toJSON() {
    return { code: this.code, message: this.message, ...this.extra };
  }
}

export const issue = (status, code, message, extra) => new DeskError(status, code, message, extra);

export const Errors = Object.freeze({
  invalid: (message = '请求参数无效') => issue(400, 'INVALID_REQUEST', message),
  adminUnauthorized: () => issue(401, 'ADMIN_UNAUTHORIZED', '访问密钥无效'),
  platformOnly: () => issue(403, 'PLATFORM_ONLY', '此操作需要平台管理员密钥'),
  deviceUnauthorized: () => issue(401, 'DEVICE_UNAUTHORIZED', '设备凭据无效或已暂停'),
  controllerUnauthorized: () => issue(401, 'CONTROLLER_UNAUTHORIZED', '控制端密钥无效或已暂停'),
  notFound: () => issue(404, 'NOT_FOUND', '接口不存在'),
  rateLimited: (message = '请求过于频繁，请稍后再试') => issue(429, 'RATE_LIMITED', message),
  internal: () => issue(500, 'INTERNAL', '服务暂时不可用'),
});
