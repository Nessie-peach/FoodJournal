import { SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { DEVICE_SCOPES, hashToken } from '../src/auth';
import { resetRateLimits } from '../src/rate-limit';
import {
  authHeaders,
  BASE_URL,
  deviceRows,
  jsonHeaders,
  readJson,
  registerDevice,
  TEST_API_KEY_PEPPER,
  TEST_REGISTRATION_TOKEN,
  type ApiErrorBody,
} from './helpers';

describe('POST /v1/devices/register', () => {
  beforeEach(() => {
    resetRateLimits();
  });

  it('成功注册，只返回一次完整 key 与默认 scope', async () => {
    const device = await registerDevice();

    expect(device.deviceId).toMatch(/^[0-9a-f-]{36}$/);
    expect(device.accountId).toMatch(/^[0-9a-f-]{36}$/);
    expect(device.apiKey.startsWith('fjdev_')).toBe(true);
    expect(device.apiKey.length).toBe('fjdev_'.length + 43);
    expect(device.apiKeyPrefix).toBe(device.apiKey.slice(0, 10));
    expect(device.scopes).toEqual([...DEVICE_SCOPES]);
  });

  it('D1 只存 HMAC 哈希与前缀，不存明文 key', async () => {
    const device = await registerDevice();
    const rows = await deviceRows();
    expect(rows).toHaveLength(1);

    const row = rows[0] as Record<string, unknown>;
    const expectedHash = await hashToken(TEST_API_KEY_PEPPER, device.apiKey);
    expect(row.token_hash).toBe(expectedHash);
    expect(String(row.token_hash)).toHaveLength(64);
    expect(String(row.token_hash)).toMatch(/^[0-9a-f]{64}$/);
    expect(row.token_prefix).toBe(device.apiKeyPrefix);
    expect(row.account_id).toBe(device.accountId);
    expect(row.id).toBe(device.deviceId);
    expect(row.revoked_at_ms).toBeNull();
    expect(row.last_seen_at_ms).toBeNull();
    expect(JSON.parse(String(row.scopes))).toEqual([...DEVICE_SCOPES]);

    // 任何列都不应包含完整 key。
    expect(JSON.stringify(rows)).not.toContain(device.apiKey);
  });

  it('注册响应不缓存（Cache-Control: no-store）', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/devices/register`, {
      method: 'POST',
      headers: jsonHeaders({ 'X-Registration-Token': TEST_REGISTRATION_TOKEN }),
      body: JSON.stringify({ name: 'iPhone' }),
    });
    expect(response.status).toBe(201);
    expect(response.headers.get('cache-control')).toBe('no-store');
  });

  it('缺少 X-Registration-Token → 401', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/devices/register`, {
      method: 'POST',
      headers: jsonHeaders(),
      body: JSON.stringify({ name: 'iPhone' }),
    });
    expect(response.status).toBe(401);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('unauthorized');
  });

  it('错误 X-Registration-Token → 403 且不回显令牌', async () => {
    const wrong = 'definitely-the-wrong-token';
    const response = await SELF.fetch(`${BASE_URL}/v1/devices/register`, {
      method: 'POST',
      headers: jsonHeaders({ 'X-Registration-Token': wrong }),
      body: JSON.stringify({ name: 'iPhone' }),
    });
    expect(response.status).toBe(403);
    const text = await response.text();
    expect(text).not.toContain(wrong);
    expect(await deviceRows()).toHaveLength(0);
  });

  it('非法 JSON → 400', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/devices/register`, {
      method: 'POST',
      headers: jsonHeaders({ 'X-Registration-Token': TEST_REGISTRATION_TOKEN }),
      body: '{not json',
    });
    expect(response.status).toBe(400);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('bad_request');
  });

  it('字段校验失败 → 422，且不回显字段值', async () => {
    const tooLongName = 'x'.repeat(200);
    const response = await SELF.fetch(`${BASE_URL}/v1/devices/register`, {
      method: 'POST',
      headers: jsonHeaders({ 'X-Registration-Token': TEST_REGISTRATION_TOKEN }),
      body: JSON.stringify({ name: tooLongName, platform: 'ios', appVersion: '1.2' }),
    });
    expect(response.status).toBe(422);
    const body = await readJson<ApiErrorBody>(response);
    expect(body.code).toBe('validation_failed');
    expect(body.message).toContain('name');
    expect(body.message).not.toContain(tooLongName);
    expect(body.requestId).toBeTruthy();
  });

  it('两次注册互相独立（不同 account/device/key）', async () => {
    const first = await registerDevice('iPhone');
    const second = await registerDevice('iPad');
    expect(first.accountId).not.toBe(second.accountId);
    expect(first.deviceId).not.toBe(second.deviceId);
    expect(first.apiKey).not.toBe(second.apiKey);
    expect(await deviceRows()).toHaveLength(2);
  });

  it('同一 IP 每小时最多 5 次注册，超过返回 429', async () => {
    const ip = '203.0.113.7';
    for (let i = 0; i < 5; i += 1) {
      const device = await registerDevice(`iPhone-${i}`, { ip });
      expect(device.deviceId).toBeTruthy();
    }

    const blocked = await SELF.fetch(`${BASE_URL}/v1/devices/register`, {
      method: 'POST',
      headers: jsonHeaders({ 'X-Registration-Token': TEST_REGISTRATION_TOKEN, 'CF-Connecting-IP': ip }),
      body: JSON.stringify({ name: 'iPhone-6' }),
    });
    expect(blocked.status).toBe(429);
    expect(blocked.headers.get('retry-after')).toBeTruthy();
    const body = await readJson<ApiErrorBody>(blocked);
    expect(body.code).toBe('rate_limited');
    expect(await deviceRows()).toHaveLength(5);
  });
});

describe('POST /v1/devices/rotate', () => {
  beforeEach(() => {
    resetRateLimits();
  });

  it('rotate 后旧 key 立即 401，新 key 可用', async () => {
    const device = await registerDevice();

    const rotate = await SELF.fetch(`${BASE_URL}/v1/devices/rotate`, {
      method: 'POST',
      headers: authHeaders(device.apiKey),
    });
    expect(rotate.status).toBe(200);
    const rotated = await readJson<{ deviceId: string; apiKey: string; apiKeyPrefix: string; rotatedAt: string }>(rotate);
    expect(rotated.deviceId).toBe(device.deviceId);
    expect(rotated.apiKey.startsWith('fjdev_')).toBe(true);
    expect(rotated.apiKey).not.toBe(device.apiKey);
    expect(rotated.apiKeyPrefix).toBe(rotated.apiKey.slice(0, 10));
    expect(Number.isNaN(Date.parse(rotated.rotatedAt))).toBe(false);

    const oldKey = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(device.apiKey) });
    expect(oldKey.status).toBe(401);

    const newKey = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(rotated.apiKey) });
    expect(newKey.status).toBe(200);
    const me = await readJson<{ account: { id: string } }>(newKey);
    expect(me.account.id).toBe(device.accountId);

    // 账户不变，只有一行设备。
    const rows = await deviceRows();
    expect(rows).toHaveLength(1);
    expect(rows[0]?.token_hash).toBe(await hashToken(TEST_API_KEY_PEPPER, rotated.apiKey));
    expect(JSON.stringify(rows)).not.toContain(device.apiKey);
    expect(JSON.stringify(rows)).not.toContain(rotated.apiKey);
  });

  it('缺少 key 时 rotate → 401', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/devices/rotate`, { method: 'POST' });
    expect(response.status).toBe(401);
  });
});

describe('POST /v1/devices/revoke', () => {
  beforeEach(() => {
    resetRateLimits();
  });

  it('撤销后当前 key 401，且 DB 记录 revoked_at_ms', async () => {
    const device = await registerDevice();
    const revoke = await SELF.fetch(`${BASE_URL}/v1/devices/revoke`, {
      method: 'POST',
      headers: authHeaders(device.apiKey),
    });
    expect(revoke.status).toBe(200);
    const body = await readJson<{ deviceId: string; revokedAt: string }>(revoke);
    expect(body.deviceId).toBe(device.deviceId);
    expect(Number.isNaN(Date.parse(body.revokedAt))).toBe(false);

    const rows = await deviceRows();
    expect(rows[0]?.revoked_at_ms).not.toBeNull();

    const me = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(device.apiKey) });
    expect(me.status).toBe(401);
  });

  it('撤销设备不会级联撤销已发出的 client key（独立凭据）', async () => {
    const device = await registerDevice();
    const create = await SELF.fetch(`${BASE_URL}/v1/clients`, {
      method: 'POST',
      headers: jsonHeaders(authHeaders(device.apiKey)),
      body: JSON.stringify({ name: 'my-mac' }),
    });
    expect(create.status).toBe(201);
    const client = await readJson<{ apiKey: string; clientId: string }>(create);

    await SELF.fetch(`${BASE_URL}/v1/devices/revoke`, { method: 'POST', headers: authHeaders(device.apiKey) });

    // Sprint 2A 语义：设备撤销不级联撤销 client（独立凭据），设备 key 立即失效。
    const deviceMe = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(device.apiKey) });
    expect(deviceMe.status).toBe(401);
    const clientMe = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(client.apiKey) });
    expect(clientMe.status).toBe(200);
  });
});
