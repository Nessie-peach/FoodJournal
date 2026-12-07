/**
 * 身份与鉴权：
 * - 设备 key（fjdev_，可写）与只读 client key（fjread_）分别查 devices / api_clients
 * - 服务端只存 HMAC-SHA256(API_KEY_PEPPER, key) 的 hex，不存明文
 * - account_id 只来自鉴权上下文，绝不接受 body/query 传入
 */
import type { MiddlewareHandler } from 'hono';
import {
  getClientByTokenHash,
  getDeviceByTokenHash,
  parseScopes,
  touchClientLastUsed,
  touchDeviceLastSeen,
} from './db';
import type { AppEnv, AuthPrincipal, Env } from './env';
import { APIError } from './errors';
import { CLIENT_KEY_PREFIX, DEVICE_KEY_PREFIX } from './ids';

/** 设备默认 scope。 */
export const DEVICE_SCOPES = ['sync:write', 'read:self', 'clients:manage', 'account:delete'] as const;

/** 只读 client key 允许的 scope（不能申请写权限）。 */
export const READ_SCOPES = ['read:meals', 'read:health', 'read:journal', 'read:advice', 'read:photos'] as const;

const BEARER_PATTERN = /^Bearer\s+(\S+)$/i;
const LAST_SEEN_THROTTLE_MS = 5 * 60 * 1000;

export function isReadScope(scope: string): boolean {
  return (READ_SCOPES as readonly string[]).includes(scope);
}

export function requirePepper(env: Env): string {
  const pepper = env.API_KEY_PEPPER;
  if (!pepper) throw APIError.internal('server is missing API_KEY_PEPPER');
  return pepper;
}

/** HMAC-SHA256(pepper, token) → hex。 */
export async function hashToken(pepper: string, token: string): Promise<string> {
  const encoder = new TextEncoder();
  const cryptoKey = await crypto.subtle.importKey(
    'raw',
    encoder.encode(pepper),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const signature = await crypto.subtle.sign('HMAC', cryptoKey, encoder.encode(token));
  const bytes = new Uint8Array(signature);
  let hex = '';
  for (const byte of bytes) hex += byte.toString(16).padStart(2, '0');
  return hex;
}

/** 常量时间字符串比较（用于注册令牌；长度差异同样在 diff 里体现）。 */
export function constantTimeEqual(a: string, b: string): boolean {
  const left = new TextEncoder().encode(a);
  const right = new TextEncoder().encode(b);
  let diff = left.length ^ right.length;
  const max = Math.max(left.length, right.length);
  for (let i = 0; i < max; i += 1) {
    diff |= (left[i] ?? 0) ^ (right[i] ?? 0);
  }
  return diff === 0;
}

export function bearerToken(header: string | null | undefined): string | null {
  if (!header) return null;
  const match = BEARER_PATTERN.exec(header.trim());
  return match?.[1] ?? null;
}

function shouldTouch(lastSeen: number | null, now: number): boolean {
  return lastSeen === null || now - lastSeen > LAST_SEEN_THROTTLE_MS;
}

/** 解析 Bearer key 并挂载 c.principal；失败一律 401（不区分缺失/无效/撤销）。 */
export const requireAuth: MiddlewareHandler<AppEnv> = async (c, next) => {
  const token = bearerToken(c.req.header('Authorization'));
  if (!token) throw APIError.unauthorized();

  const pepper = requirePepper(c.env);
  const tokenHash = await hashToken(pepper, token);
  const now = Date.now();
  let principal: AuthPrincipal;

  if (token.startsWith(DEVICE_KEY_PREFIX)) {
    const device = await getDeviceByTokenHash(c.env.DB, tokenHash);
    if (!device || device.revoked_at_ms !== null) throw APIError.unauthorized();
    if (shouldTouch(device.last_seen_at_ms, now)) {
      await touchDeviceLastSeen(c.env.DB, device.id, now);
    }
    principal = {
      type: 'device',
      id: device.id,
      accountId: device.account_id,
      scopes: parseScopes(device.scopes),
      keyPrefix: device.token_prefix,
    };
  } else if (token.startsWith(CLIENT_KEY_PREFIX)) {
    const client = await getClientByTokenHash(c.env.DB, tokenHash);
    if (!client || client.revoked_at_ms !== null) throw APIError.unauthorized();
    if (shouldTouch(client.last_used_at_ms, now)) {
      await touchClientLastUsed(c.env.DB, client.id, now);
    }
    principal = {
      type: 'client',
      id: client.id,
      accountId: client.account_id,
      scopes: parseScopes(client.scopes),
      keyPrefix: client.token_prefix,
    };
  } else {
    throw APIError.unauthorized();
  }

  c.set('principal', principal);
  await next();
};

/** 设备能力（rotate/revoke/创建 client）：client key 一律 403。 */
export const requireDevice: MiddlewareHandler<AppEnv> = async (c, next) => {
  const principal = c.get('principal');
  if (!principal) throw APIError.unauthorized();
  if (principal.type !== 'device') throw APIError.forbidden('this endpoint requires a device key');
  await next();
};

export function requireScope(scope: string): MiddlewareHandler<AppEnv> {
  return async (c, next) => {
    const principal = c.get('principal');
    if (!principal) throw APIError.unauthorized();
    if (!principal.scopes.includes(scope)) throw APIError.forbidden(`missing required scope: ${scope}`);
    await next();
  };
}

/**
 * 读取能力（Sprint 2B2B）：
 * - 设备 key：有 `read:self` 即可读自己账户的全部数据；
 * - client key：必须显式持有全部要求的 `read:*`（导出需要 5 个读 scope）。
 *
 * 只校验 scope，不接受 body/query 里的 accountId —— 账户永远来自鉴权上下文。
 */
export function requireReadScope(...scopes: readonly string[]): MiddlewareHandler<AppEnv> {
  const required = scopes.length > 0 ? scopes : ['read:self'];
  return async (c, next) => {
    const principal = c.get('principal');
    if (!principal) throw APIError.unauthorized();
    const allowed =
      principal.type === 'device'
        ? principal.scopes.includes('read:self')
        : required.every((scope) => principal.scopes.includes(scope));
    if (!allowed) throw APIError.forbidden(`missing required scope: ${required.join(', ')}`);
    await next();
  };
}
