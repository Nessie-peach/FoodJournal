import { SELF } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { resetRateLimits } from '../src/rate-limit';
import {
  authHeaders,
  BASE_URL,
  createClient,
  jsonHeaders,
  readJson,
  registerDevice,
} from './helpers';

interface MeBody {
  account: { id: string; type: string; createdAt: string };
  principal: { type: string; id: string; keyPrefix: string; name?: string | null };
  scopes: string[];
}

describe('账户隔离', () => {
  beforeEach(() => {
    resetRateLimits();
  });

  it('两个账户的 /v1/me 只返回自己', async () => {
    const a = await registerDevice('iPhone-A');
    const b = await registerDevice('iPhone-B');
    expect(a.accountId).not.toBe(b.accountId);

    const meA = await readJson<MeBody>(await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(a.apiKey) }));
    const meB = await readJson<MeBody>(await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(b.apiKey) }));

    expect(meA.account.id).toBe(a.accountId);
    expect(meA.principal.id).toBe(a.deviceId);
    expect(meB.account.id).toBe(b.accountId);
    expect(meB.principal.id).toBe(b.deviceId);
    expect(meA.account.id).not.toBe(meB.account.id);
  });

  it('GET /v1/clients 不返回其他账户的 client', async () => {
    const a = await registerDevice('iPhone-A');
    const b = await registerDevice('iPhone-B');
    await createClient(a.apiKey, { name: 'a-mac' });
    await createClient(b.apiKey, { name: 'b-mac' });

    const listA = await readJson<{ clients: { name: string }[] }>(
      await SELF.fetch(`${BASE_URL}/v1/clients`, { headers: authHeaders(a.apiKey) }),
    );
    const listB = await readJson<{ clients: { name: string }[] }>(
      await SELF.fetch(`${BASE_URL}/v1/clients`, { headers: authHeaders(b.apiKey) }),
    );

    expect(listA.clients.map((client) => client.name)).toEqual(['a-mac']);
    expect(listB.clients.map((client) => client.name)).toEqual(['b-mac']);
  });

  it('删除其他账户的 client → 404（不泄露存在性）', async () => {
    const a = await registerDevice('iPhone-A');
    const b = await registerDevice('iPhone-B');
    const bClient = await createClient(b.apiKey, { name: 'b-mac' });

    const response = await SELF.fetch(`${BASE_URL}/v1/clients/${bClient.clientId}`, {
      method: 'DELETE',
      headers: authHeaders(a.apiKey),
    });
    expect(response.status).toBe(404);
    const body = await readJson<{ code: string; message: string }>(response);
    expect(body.code).toBe('not_found');
    expect(body.message).toBe('client not found');

    // B 的 client 仍然可用。
    const stillValid = await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(bClient.apiKey) });
    expect(stillValid.status).toBe(200);
  });

  it('account_id 只来自鉴权上下文：body/query 注入被忽略', async () => {
    const a = await registerDevice('iPhone-A');
    const b = await registerDevice('iPhone-B');

    const response = await SELF.fetch(`${BASE_URL}/v1/clients?accountId=${b.accountId}`, {
      method: 'POST',
      headers: jsonHeaders(authHeaders(a.apiKey)),
      body: JSON.stringify({ name: 'injected', accountId: b.accountId }),
    });
    expect(response.status).toBe(201);

    const listB = await readJson<{ clients: { name: string }[] }>(
      await SELF.fetch(`${BASE_URL}/v1/clients`, { headers: authHeaders(b.apiKey) }),
    );
    expect(listB.clients).toHaveLength(0);

    const listA = await readJson<{ clients: { name: string }[] }>(
      await SELF.fetch(`${BASE_URL}/v1/clients`, { headers: authHeaders(a.apiKey) }),
    );
    expect(listA.clients.map((client) => client.name)).toEqual(['injected']);
  });

  it('设备 key 不能读取别人的账户信息（没有跨账户入口）', async () => {
    const a = await registerDevice('iPhone-A');
    void (await registerDevice('iPhone-B'));

    const me = await readJson<MeBody>(await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(a.apiKey) }));
    expect(me.account.id).toBe(a.accountId);
    expect(JSON.stringify(me)).not.toContain(a.apiKey);
  });
});
