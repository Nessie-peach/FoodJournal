import { SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { READ_SCOPES } from '../src/auth';
import { resetRateLimits } from '../src/rate-limit';
import {
  authHeaders,
  BASE_URL,
  clientRows,
  createClient,
  jsonHeaders,
  readJson,
  registerDevice,
  type ApiErrorBody,
} from './helpers';

interface ClientDto {
  id: string;
  name: string;
  keyPrefix: string;
  scopes: string[];
  createdAt: string;
  lastUsedAt: string | null;
  revokedAt: string | null;
}

describe('POST /v1/clients', () => {
  beforeEach(() => {
    resetRateLimits();
  });

  it('设备 key 创建只读 client key，默认 5 个 read scope', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey, { name: 'my-mac' });

    expect(client.clientId).toMatch(/^[0-9a-f-]{36}$/);
    expect(client.name).toBe('my-mac');
    expect(client.apiKey.startsWith('fjread_')).toBe(true);
    expect(client.apiKeyPrefix).toBe(client.apiKey.slice(0, 10));
    expect(client.scopes).toEqual([...READ_SCOPES]);
    expect(Number.isNaN(Date.parse(client.createdAt))).toBe(false);

    const rows = await clientRows();
    expect(rows).toHaveLength(1);
    expect(rows[0]?.account_id).toBe(device.accountId);
    expect(JSON.stringify(rows)).not.toContain(client.apiKey);
  });

  it('可指定只读 scope 子集', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey, { name: 'home-assistant', scopes: ['read:meals', 'read:health'] });
    expect(client.scopes).toEqual(['read:meals', 'read:health']);
  });

  it('拒绝写入/设备 scope → 422', async () => {
    const device = await registerDevice();
    const response = await SELF.fetch(`${BASE_URL}/v1/clients`, {
      method: 'POST',
      headers: jsonHeaders(authHeaders(device.apiKey)),
      body: JSON.stringify({ name: 'bad', scopes: ['sync:write'] }),
    });
    expect(response.status).toBe(422);
    const body = await readJson<ApiErrorBody>(response);
    expect(body.code).toBe('validation_failed');
    expect(body.message).toContain('read-only');
    expect(await clientRows()).toHaveLength(0);
  });

  it('缺少 name → 422', async () => {
    const device = await registerDevice();
    const response = await SELF.fetch(`${BASE_URL}/v1/clients`, {
      method: 'POST',
      headers: jsonHeaders(authHeaders(device.apiKey)),
      body: JSON.stringify({ scopes: ['read:meals'] }),
    });
    expect(response.status).toBe(422);
  });
});

describe('GET /v1/clients', () => {
  beforeEach(() => {
    resetRateLimits();
  });

  it('只返回前缀/名称/scope/时间，不返回完整 key', async () => {
    const device = await registerDevice();
    const created = await createClient(device.apiKey, { name: 'my-mac' });

    const response = await SELF.fetch(`${BASE_URL}/v1/clients`, { headers: authHeaders(device.apiKey) });
    expect(response.status).toBe(200);
    const text = await response.text();
    expect(text).not.toContain(created.apiKey);
    expect(text).not.toContain('apiKey');
    expect(text).not.toContain('token_hash');

    const body = JSON.parse(text) as { clients: ClientDto[] };
    expect(body.clients).toHaveLength(1);
    expect(body.clients[0]?.keyPrefix).toBe(created.apiKeyPrefix);
    expect(body.clients[0]?.scopes).toEqual([...READ_SCOPES]);
    expect(body.clients[0]?.revokedAt).toBeNull();
  });

  it('撤销后的 client 默认不出现在列表，includeRevoked=true 可查', async () => {
    const device = await registerDevice();
    const created = await createClient(device.apiKey, { name: 'my-mac' });

    const revoke = await SELF.fetch(`${BASE_URL}/v1/clients/${created.clientId}`, {
      method: 'DELETE',
      headers: authHeaders(device.apiKey),
    });
    expect(revoke.status).toBe(200);

    const active = await readJson<{ clients: ClientDto[] }>(
      await SELF.fetch(`${BASE_URL}/v1/clients`, { headers: authHeaders(device.apiKey) }),
    );
    expect(active.clients).toHaveLength(0);

    const all = await readJson<{ clients: ClientDto[] }>(
      await SELF.fetch(`${BASE_URL}/v1/clients?includeRevoked=true`, { headers: authHeaders(device.apiKey) }),
    );
    expect(all.clients).toHaveLength(1);
    expect(all.clients[0]?.revokedAt).not.toBeNull();
  });

  it('client key 自己不能列出 clients → 403', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey);
    const response = await SELF.fetch(`${BASE_URL}/v1/clients`, { headers: authHeaders(client.apiKey) });
    expect(response.status).toBe(403);
  });
});

describe('DELETE /v1/clients/{id}', () => {
  beforeEach(() => {
    resetRateLimits();
  });

  it('撤销后 client key 立即 401', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey);

    const before = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(client.apiKey) });
    expect(before.status).toBe(200);

    const revoke = await SELF.fetch(`${BASE_URL}/v1/clients/${client.clientId}`, {
      method: 'DELETE',
      headers: authHeaders(device.apiKey),
    });
    expect(revoke.status).toBe(200);
    const body = await readJson<{ clientId: string; revokedAt: string }>(revoke);
    expect(body.clientId).toBe(client.clientId);
    expect(Number.isNaN(Date.parse(body.revokedAt))).toBe(false);

    const after = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(client.apiKey) });
    expect(after.status).toBe(401);
  });

  it('重复撤销幂等（仍为 200）', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey);
    const first = await SELF.fetch(`${BASE_URL}/v1/clients/${client.clientId}`, {
      method: 'DELETE',
      headers: authHeaders(device.apiKey),
    });
    const second = await SELF.fetch(`${BASE_URL}/v1/clients/${client.clientId}`, {
      method: 'DELETE',
      headers: authHeaders(device.apiKey),
    });
    expect(first.status).toBe(200);
    expect(second.status).toBe(200);
  });

  it('不存在的 client id → 404', async () => {
    const device = await registerDevice();
    const response = await SELF.fetch(`${BASE_URL}/v1/clients/00000000-0000-0000-0000-000000000000`, {
      method: 'DELETE',
      headers: authHeaders(device.apiKey),
    });
    expect(response.status).toBe(404);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('not_found');
  });
});

describe('client key 的读能力', () => {
  beforeEach(() => {
    resetRateLimits();
  });

  it('client key 可读 /v1/me，只显示 client 信息与 scope', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey, { name: 'my-mac', scopes: ['read:meals'] });

    const response = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(client.apiKey) });
    expect(response.status).toBe(200);
    const text = await response.text();
    expect(text).not.toContain(client.apiKey);
    expect(text).not.toContain('fjread_' + client.apiKey.slice('fjread_'.length));

    const body = JSON.parse(text) as {
      account: { id: string; type: string };
      principal: { type: string; id: string; keyPrefix: string; name: string };
      scopes: string[];
    };
    expect(body.account.id).toBe(device.accountId);
    expect(body.account.type).toBe('anonymous');
    expect(body.principal.type).toBe('client');
    expect(body.principal.id).toBe(client.clientId);
    expect(body.principal.keyPrefix).toBe(client.apiKeyPrefix);
    expect(body.scopes).toEqual(['read:meals']);
    expect(body).not.toHaveProperty('apiKey');
    expect(body.principal).not.toHaveProperty('apiKey');
  });
});
