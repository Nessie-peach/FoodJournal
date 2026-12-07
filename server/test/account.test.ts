/**
 * Sprint 2B2B：`DELETE /v1/account` 账户删除（硬删 D1 行 + R2 对象）。
 *
 * 覆盖：设备 key + account:delete 的 scope 校验、client key 403、D1 全清、R2 清空、
 *       旧设备/client key 立即 401、跨账户不能删、重复删除 401、响应不回显 key。
 */
import { env, SELF } from 'cloudflare:test';
import { describe, expect, it } from 'vitest';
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

const SENT_AT = '2026-10-27T12:00:00Z';

/** 删除后必须为空的表（`accounts` 的主键列是 id，其余是 account_id）。 */
const ACCOUNT_TABLES: readonly { table: string; column: string }[] = [
  { table: 'accounts', column: 'id' },
  { table: 'devices', column: 'account_id' },
  { table: 'api_clients', column: 'account_id' },
  { table: 'meals', column: 'account_id' },
  { table: 'food_items', column: 'account_id' },
  { table: 'photos', column: 'account_id' },
  { table: 'weights', column: 'account_id' },
  { table: 'journals', column: 'account_id' },
  { table: 'advices', column: 'account_id' },
  { table: 'health_snapshots', column: 'account_id' },
  { table: 'workouts', column: 'account_id' },
  { table: 'auth_identities', column: 'account_id' },
  { table: 'sync_batches', column: 'account_id' },
];

interface DeleteAccountResponse {
  deleted: boolean;
  accountId: string;
}

function mealEntry(id: string, businessDay: string): Record<string, unknown> {
  return {
    id,
    occurredAt: `${businessDay}T10:00:00Z`,
    businessDay,
    mealType: 'lunch',
    name: `meal-${businessDay}`,
    items: [
      {
        id: crypto.randomUUID(),
        name: '牛肉面',
        calories: 550,
        protein: 25,
        carbs: 60,
        fat: 15,
        source: 'official',
      },
    ],
    photos: [],
    clientUpdatedAt: `${businessDay}T11:00:00Z`,
  };
}

async function pushOk(apiKey: string, changes: Record<string, unknown>): Promise<void> {
  const response = await SELF.fetch(`${BASE_URL}/v1/sync/push`, {
    method: 'POST',
    headers: jsonHeaders(authHeaders(apiKey)),
    body: JSON.stringify({
      batchId: crypto.randomUUID().toUpperCase(),
      sentAt: SENT_AT,
      schemaVersion: 1,
      changes: {
        meals: [],
        weights: [],
        journals: [],
        advices: [],
        healthSnapshots: [],
        workouts: [],
        deletions: [],
        ...changes,
      },
    }),
  });
  if (response.status !== 200) {
    throw new Error(`push failed: ${response.status} ${await response.text()}`);
  }
}

function jpegBytes(payload: string): Uint8Array {
  return new Uint8Array([0xff, 0xd8, 0xff, 0xe0, ...new TextEncoder().encode(payload), 0xff, 0xd9]);
}

async function putPhoto(apiKey: string, mealId: string, index: number, bytes: Uint8Array): Promise<void> {
  const response = await SELF.fetch(`${BASE_URL}/v1/meals/${mealId}/photos/${index}`, {
    method: 'PUT',
    headers: { ...authHeaders(apiKey), 'Content-Type': 'image/jpeg' },
    body: bytes,
  });
  if (response.status !== 200) {
    throw new Error(`put photo failed: ${response.status} ${await response.text()}`);
  }
}

async function seedFull(apiKey: string): Promise<{ mealId: string; photoKeys: string[] }> {
  const mealId = crypto.randomUUID();
  await pushOk(apiKey, {
    meals: [mealEntry(mealId, '2026-10-27')],
    weights: [{ id: crypto.randomUUID(), occurredAt: '2026-10-27T07:00:00Z', weightKg: 72, clientUpdatedAt: SENT_AT }],
    journals: [
      {
        id: crypto.randomUUID(),
        businessDay: '2026-10-27',
        date: '2026-10-27T04:00:00Z',
        text: '小记',
        clientUpdatedAt: SENT_AT,
      },
    ],
    advices: [
      {
        id: crypto.randomUUID(),
        businessDay: '2026-10-27',
        channel: 'journal',
        content: '建议',
        date: '2026-10-27T04:00:00Z',
        generatedAt: '2026-10-27T05:00:00Z',
        modelTag: 'glm-4.7',
        clientUpdatedAt: SENT_AT,
      },
    ],
    healthSnapshots: [
      {
        id: crypto.randomUUID(),
        date: '2026-10-27T04:00:00Z',
        healthKit: { activeKcal: 400 },
        garmin: { steps: 8000 },
        workouts: [],
        syncedAt: '2026-10-27T04:00:00Z',
        clientUpdatedAt: SENT_AT,
      },
    ],
    workouts: [
      {
        id: crypto.randomUUID(),
        uuid: crypto.randomUUID(),
        activityType: 'running',
        durationMinutes: 40,
        energyKcal: 300,
        startAt: '2026-10-27T08:00:00Z',
      },
    ],
  });

  await putPhoto(apiKey, mealId, 0, jpegBytes(`delete-photo-0-${mealId}`));
  await putPhoto(apiKey, mealId, 1, jpegBytes(`delete-photo-1-${mealId}`));

  const { results } = await env.DB.prepare('SELECT r2_key FROM photos WHERE meal_id = ?').bind(mealId).all<{
    r2_key: string;
  }>();
  const photoKeys = (results ?? []).map((row) => row.r2_key);
  return { mealId, photoKeys };
}

async function countFor(table: string, column: string, accountId: string): Promise<number> {
  const row = await env.DB.prepare(`SELECT COUNT(*) AS total FROM ${table} WHERE ${column} = ?`)
    .bind(accountId)
    .first<{ total: number }>();
  return row?.total ?? -1;
}

function deleteAccount(apiKey: string): Promise<Response> {
  return SELF.fetch(`${BASE_URL}/v1/account`, { method: 'DELETE', headers: authHeaders(apiKey) });
}

/* ------------------------------------------------------------------ *
 * 1. 鉴权与 scope
 * ------------------------------------------------------------------ */

describe('DELETE /v1/account：鉴权与 scope', () => {
  it('无 token → 401，账户与数据保留', async () => {
    const device = await registerDevice();
    await pushOk(device.apiKey, { meals: [mealEntry(crypto.randomUUID(), '2026-10-27')] });

    const response = await SELF.fetch(`${BASE_URL}/v1/account`, { method: 'DELETE' });
    expect(response.status).toBe(401);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('unauthorized');
    expect(await countFor('meals', 'account_id', device.accountId)).toBe(1);
  });

  it('client key → 403（必须设备 key）', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey, { name: 'reader', scopes: ['read:meals'] });

    const response = await deleteAccount(client.apiKey);
    expect(response.status).toBe(403);
    const body = await readJson<ApiErrorBody>(response);
    expect(body.code).toBe('forbidden');
    expect(JSON.stringify(body)).not.toContain(client.apiKey);
    expect(await countFor('accounts', 'id', device.accountId)).toBe(1);
  });

  it('设备 key 缺 account:delete → 403，账户保留', async () => {
    const deviceKey = 'fjdev_delete_without_scope_0001';
    const { accountId } = await insertDeviceWithScopes({ apiKey: deviceKey, scopes: ['sync:write', 'read:self'] });

    const response = await deleteAccount(deviceKey);
    expect(response.status).toBe(403);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('forbidden');
    expect(await countFor('accounts', 'id', accountId)).toBe(1);
    expect(await countFor('devices', 'account_id', accountId)).toBe(1);
  });
});

/* ------------------------------------------------------------------ *
 * 2. 删除效果
 * ------------------------------------------------------------------ */

describe('DELETE /v1/account：硬删 D1 + R2', () => {
  it('删除后 D1 全清、R2 清空、旧设备 key 与 client key 立即 401', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey, { name: 'reader', scopes: ['read:meals'] });
    const { photoKeys } = await seedFull(device.apiKey);

    // 前置断言：确实有数据。
    expect(await countFor('meals', 'account_id', device.accountId)).toBe(1);
    expect(photoKeys).toHaveLength(2);
    for (const key of photoKeys) expect(await env.PHOTOS.head(key)).not.toBeNull();

    const response = await deleteAccount(device.apiKey);
    expect(response.status).toBe(200);
    const text = await response.text();
    const body = JSON.parse(text) as DeleteAccountResponse;
    expect(body).toEqual({ deleted: true, accountId: device.accountId });
    expect(text).not.toContain(device.apiKey);
    expect(text).not.toContain(client.apiKey);

    for (const entry of ACCOUNT_TABLES) {
      expect(await countFor(entry.table, entry.column, device.accountId), entry.table).toBe(0);
    }

    const listed = await env.PHOTOS.list({ prefix: `${device.accountId}/` });
    expect(listed.objects).toEqual([]);
    for (const key of photoKeys) expect(await env.PHOTOS.head(key)).toBeNull();

    // 旧 key 立即失效。
    expect((await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(device.apiKey) })).status).toBe(401);
    expect((await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(client.apiKey) })).status).toBe(401);
    expect((await SELF.fetch(`${BASE_URL}/v1/meals`, { headers: authHeaders(device.apiKey) })).status).toBe(401);
    expect((await SELF.fetch(`${BASE_URL}/v1/export`, { headers: authHeaders(client.apiKey) })).status).toBe(401);
  });

  it('push 用的设备 key 在删除后也 401', async () => {
    const device = await registerDevice();
    await seedFull(device.apiKey);
    expect((await deleteAccount(device.apiKey)).status).toBe(200);

    const response = await SELF.fetch(`${BASE_URL}/v1/sync/push`, {
      method: 'POST',
      headers: jsonHeaders(authHeaders(device.apiKey)),
      body: JSON.stringify({
        batchId: crypto.randomUUID().toUpperCase(),
        sentAt: SENT_AT,
        schemaVersion: 1,
        changes: {
          meals: [],
          weights: [],
          journals: [],
          advices: [],
          healthSnapshots: [],
          workouts: [],
          deletions: [],
        },
      }),
    });
    expect(response.status).toBe(401);
  });

  it('重复删除 → 401（账户已不存在）', async () => {
    const device = await registerDevice();
    await pushOk(device.apiKey, { meals: [mealEntry(crypto.randomUUID(), '2026-10-27')] });

    expect((await deleteAccount(device.apiKey)).status).toBe(200);
    const second = await deleteAccount(device.apiKey);
    expect(second.status).toBe(401);
    expect((await readJson<ApiErrorBody>(second)).code).toBe('unauthorized');
  });

  it('跨账户：删自己的账户不影响别人的数据与 key', async () => {
    const accountA = await registerDevice('iPhone-A');
    const accountB = await registerDevice('iPhone-B');
    const seededB = await seedFull(accountB.apiKey);
    await seedFull(accountA.apiKey);

    expect((await deleteAccount(accountA.apiKey)).status).toBe(200);

    for (const entry of ACCOUNT_TABLES) {
      expect(await countFor(entry.table, entry.column, accountA.accountId), entry.table).toBe(0);
    }
    // B 的数据完全保留。
    expect(await countFor('meals', 'account_id', accountB.accountId)).toBe(1);
    expect(await countFor('photos', 'account_id', accountB.accountId)).toBe(2);
    expect(await countFor('devices', 'account_id', accountB.accountId)).toBe(1);
    for (const key of seededB.photoKeys) expect(await env.PHOTOS.head(key)).not.toBeNull();
    expect((await SELF.fetch(`${BASE_URL}/v1/me`, { headers: authHeaders(accountB.apiKey) })).status).toBe(200);

    const mealsOfB = await SELF.fetch(`${BASE_URL}/v1/meals`, { headers: authHeaders(accountB.apiKey) });
    expect(mealsOfB.status).toBe(200);
    const body = await readJson<{ data: { id: string }[] }>(mealsOfB);
    expect(body.data.map((meal) => meal.id)).toEqual([seededB.mealId]);
  });

  it('删除只清理本账户前缀的 R2 对象', async () => {
    const accountA = await registerDevice('iPhone-A');
    const accountB = await registerDevice('iPhone-B');
    const seededA = await seedFull(accountA.apiKey);
    const seededB = await seedFull(accountB.apiKey);

    expect((await deleteAccount(accountA.apiKey)).status).toBe(200);

    // 本账户的对象全没了，别的账户的对象一个不少（同文件其他用例的对象不参与断言）。
    for (const key of seededA.photoKeys) expect(await env.PHOTOS.head(key)).toBeNull();
    for (const key of seededB.photoKeys) expect(await env.PHOTOS.head(key)).not.toBeNull();
    expect((await env.PHOTOS.list({ prefix: `${accountA.accountId}/` })).objects).toEqual([]);
    expect((await env.PHOTOS.list({ prefix: `${accountB.accountId}/` })).objects).toHaveLength(2);
  });
});
