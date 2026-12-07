/** 测试工具：只经过 HTTP 面（SELF.fetch）与 D1 断言行事。 */
import { env, SELF } from 'cloudflare:test';
import { hashToken } from '../src/auth';
import { newId, tokenPrefix } from '../src/ids';

export const BASE_URL = 'https://api.test';
/** 与 vitest.config.ts 中的测试占位值一致（不是真实密钥）。 */
export const TEST_REGISTRATION_TOKEN = 'test-registration-token';
export const TEST_API_KEY_PEPPER = 'test-api-key-pepper';

export interface RegisteredDevice {
  deviceId: string;
  accountId: string;
  apiKey: string;
  apiKeyPrefix: string;
  scopes: string[];
}

export interface CreatedClient {
  clientId: string;
  name: string;
  apiKey: string;
  apiKeyPrefix: string;
  scopes: string[];
  createdAt: string;
}

export interface ApiErrorBody {
  code: string;
  message: string;
  requestId?: string;
}

export function authHeaders(apiKey: string): Record<string, string> {
  return { Authorization: `Bearer ${apiKey}` };
}

export function jsonHeaders(extra: Record<string, string> = {}): Record<string, string> {
  return { 'Content-Type': 'application/json', ...extra };
}

export async function readJson<T>(response: Response): Promise<T> {
  return (await response.json()) as T;
}

export async function registerDevice(
  name = 'iPhone',
  options: { registrationToken?: string | null; ip?: string } = {},
): Promise<RegisteredDevice> {
  const headers = jsonHeaders();
  const token = options.registrationToken === undefined ? TEST_REGISTRATION_TOKEN : options.registrationToken;
  if (token !== null) headers['X-Registration-Token'] = token;
  if (options.ip) headers['CF-Connecting-IP'] = options.ip;

  const response = await SELF.fetch(`${BASE_URL}/v1/devices/register`, {
    method: 'POST',
    headers,
    body: JSON.stringify({ name, platform: 'ios', appVersion: '1.2' }),
  });
  if (response.status !== 201) {
    throw new Error(`register failed: ${response.status} ${await response.text()}`);
  }
  return readJson<RegisteredDevice>(response);
}

export async function createClient(
  deviceKey: string,
  body: { name: string; scopes?: string[] } = { name: 'my-mac' },
): Promise<CreatedClient> {
  const response = await SELF.fetch(`${BASE_URL}/v1/clients`, {
    method: 'POST',
    headers: jsonHeaders(authHeaders(deviceKey)),
    body: JSON.stringify(body),
  });
  if (response.status !== 201) {
    throw new Error(`create client failed: ${response.status} ${await response.text()}`);
  }
  return readJson<CreatedClient>(response);
}

/** 直接写 D1 造一个 scope 受限的设备（用于 403 scope 断言）。 */
export async function insertDeviceWithScopes(options: {
  apiKey: string;
  scopes: readonly string[];
  name?: string;
}): Promise<{ accountId: string; deviceId: string }> {
  const accountId = newId();
  const deviceId = newId();
  const now = Date.now();
  await env.DB.batch([
    env.DB.prepare(
      'INSERT INTO accounts (id, type, created_at_ms, updated_at_ms, deleted_at_ms) VALUES (?, ?, ?, ?, NULL)',
    ).bind(accountId, 'anonymous', now, now),
    env.DB.prepare(
      `INSERT INTO devices
         (id, account_id, name, platform, app_version, token_hash, token_prefix, scopes,
          recovery_code_hash, created_at_ms, last_seen_at_ms, revoked_at_ms)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, NULL, NULL)`,
    ).bind(
      deviceId,
      accountId,
      options.name ?? 'limited-device',
      'ios',
      '1.2',
      await hashToken(TEST_API_KEY_PEPPER, options.apiKey),
      tokenPrefix(options.apiKey),
      JSON.stringify([...options.scopes]),
      now,
    ),
  ]);
  return { accountId, deviceId };
}

export async function deviceRows(): Promise<Record<string, unknown>[]> {
  const { results } = await env.DB.prepare('SELECT * FROM devices').all<Record<string, unknown>>();
  return results ?? [];
}

export async function clientRows(): Promise<Record<string, unknown>[]> {
  const { results } = await env.DB.prepare('SELECT * FROM api_clients').all<Record<string, unknown>>();
  return results ?? [];
}
