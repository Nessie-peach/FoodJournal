import { SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { resetRateLimits } from '../src/rate-limit';
import {
  authHeaders,
  BASE_URL,
  createClient,
  insertDeviceWithScopes,
  jsonHeaders,
  readJson,
  registerDevice,
  type ApiErrorBody,
} from './helpers';

describe('鉴权中间件', () => {
  beforeEach(() => {
    resetRateLimits();
  });

  it('缺少 Authorization → 401', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/me`);
    expect(response.status).toBe(401);
    expect(response.headers.get('www-authenticate')).toBe('Bearer');
    const body = await readJson<ApiErrorBody>(response);
    expect(body.code).toBe('unauthorized');
    expect(body.requestId).toBeTruthy();
  });

  it('非 Bearer scheme → 401', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: { Authorization: 'Basic abc' } });
    expect(response.status).toBe(401);
  });

  it('未知设备 key → 401，且不在响应里回显 key', async () => {
    const apiKey = `fjdev_${'a'.repeat(43)}`;
    const response = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(apiKey) });
    expect(response.status).toBe(401);
    const text = await response.text();
    expect(text).not.toContain(apiKey);
    expect(text).not.toContain('a'.repeat(20));
  });

  it('未知前缀的 key → 401', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders('sk_live_something') });
    expect(response.status).toBe(401);
  });

  it('注册后被撤销的设备 key → 401', async () => {
    const device = await registerDevice();
    const revoke = await SELF.fetch(`${BASE_URL}/v1/devices/revoke`, {
      method: 'POST',
      headers: authHeaders(device.apiKey),
    });
    expect(revoke.status).toBe(200);

    const response = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(device.apiKey) });
    expect(response.status).toBe(401);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('unauthorized');
  });

  it('client key 不能 rotate 设备 → 403', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey);
    const response = await SELF.fetch(`${BASE_URL}/v1/devices/rotate`, {
      method: 'POST',
      headers: authHeaders(client.apiKey),
    });
    expect(response.status).toBe(403);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('forbidden');
  });

  it('client key 不能 revoke 设备 → 403', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey);
    const response = await SELF.fetch(`${BASE_URL}/v1/devices/revoke`, {
      method: 'POST',
      headers: authHeaders(client.apiKey),
    });
    expect(response.status).toBe(403);
  });

  it('client key 不能创建 client → 403', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey);
    const response = await SELF.fetch(`${BASE_URL}/v1/clients`, {
      method: 'POST',
      headers: jsonHeaders(authHeaders(client.apiKey)),
      body: JSON.stringify({ name: 'escalation' }),
    });
    expect(response.status).toBe(403);
    const body = await readJson<ApiErrorBody>(response);
    expect(body.code).toBe('forbidden');
    expect(body.message).toContain('device key');
  });

  it('设备缺少 clients:manage scope → 403', async () => {
    const apiKey = `fjdev_${'b'.repeat(43)}`;
    const { accountId } = await insertDeviceWithScopes({ apiKey, scopes: ['read:self'] });

    const forbidden = await SELF.fetch(`${BASE_URL}/v1/clients`, { headers: authHeaders(apiKey) });
    expect(forbidden.status).toBe(403);
    const body = await readJson<ApiErrorBody>(forbidden);
    expect(body.code).toBe('forbidden');
    expect(body.message).toContain('clients:manage');

    // 同一设备仍然能读自己的 /v1/me（该端点只要求有效 key）。
    const me = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(apiKey) });
    expect(me.status).toBe(200);
    const meBody = await readJson<{ account: { id: string } }>(me);
    expect(meBody.account.id).toBe(accountId);
  });

  it('scope 不足时不能删除 client → 403', async () => {
    const apiKey = `fjdev_${'c'.repeat(43)}`;
    await insertDeviceWithScopes({ apiKey, scopes: ['read:self'] });
    const response = await SELF.fetch(`${BASE_URL}/v1/clients/some-id`, {
      method: 'DELETE',
      headers: authHeaders(apiKey),
    });
    expect(response.status).toBe(403);
  });
});
