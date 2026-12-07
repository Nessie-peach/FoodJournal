/**
 * Sprint 2B2B：`GET /v1/export` 全量导出。
 *
 * 覆盖：scope（设备 read:self；client 必须全部读 scope）、不泄露凭据/account_id/R2 key、
 *       照片只元数据 + 相对 URL（永不内联二进制）、includeDeleted 墓碑语义、
 *       includePhotos/includeDeleted 参数校验、账户隔离、各实体字段齐全。
 */
import { SELF } from 'cloudflare:test';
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
const ALL_READ_SCOPES = ['read:meals', 'read:health', 'read:journal', 'read:advice', 'read:photos'];

interface ExportEnvelope {
  schemaVersion: number;
  generatedAt: string;
  timeZone: string;
  businessDayBoundaryHour: number;
  data: {
    meals: ExportMeal[];
    weights: { id: string; occurredAt: string; weightKg: number }[];
    journals: { id: string; businessDay: string; text: string }[];
    advices: { id: string; channel: string; content: string }[];
    healthSnapshots: {
      id: string;
      date: string;
      healthKit: Record<string, unknown> | null;
      garmin: Record<string, unknown> | null;
      workouts: { id: string; activityType: string }[];
    }[];
    workouts: { id: string; activityType: string }[];
  };
}

interface ExportMeal {
  id: string;
  businessDay: string;
  name: string;
  items: { id: string; name: string }[];
  photos: { index: number; contentType: string; sizeBytes: number; sha256: string; url: string }[];
  deletedAt?: string | null;
}

/* ------------------------------------------------------------------ *
 * 夹具
 * ------------------------------------------------------------------ */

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

function mealEntry(id: string, businessDay: string, name = `meal-${businessDay}`): Record<string, unknown> {
  return {
    id,
    occurredAt: `${businessDay}T10:00:00Z`,
    businessDay,
    mealType: 'lunch',
    name,
    items: [
      {
        id: crypto.randomUUID(),
        name: `${name}-item-0`,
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

function weightEntry(id: string, occurredAt: string, weightKg: number): Record<string, unknown> {
  return { id, occurredAt, weightKg, clientUpdatedAt: SENT_AT };
}

function journalEntry(id: string, businessDay: string, text: string): Record<string, unknown> {
  return { id, businessDay, date: `${businessDay}T04:00:00Z`, text, clientUpdatedAt: SENT_AT };
}

function adviceEntry(id: string, businessDay: string, channel: string, content: string): Record<string, unknown> {
  return {
    id,
    businessDay,
    channel,
    content,
    date: `${businessDay}T04:00:00Z`,
    generatedAt: `${businessDay}T05:00:00Z`,
    modelTag: 'glm-4.7',
    clientUpdatedAt: SENT_AT,
  };
}

function workoutEntry(id: string, startAt: string, activityType = 'running'): Record<string, unknown> {
  return { id, uuid: id, activityType, durationMinutes: 42, energyKcal: 320, startAt };
}

function snapshotEntry(id: string, date: string): Record<string, unknown> {
  return {
    id,
    date,
    healthKit: { activeKcal: 400 },
    garmin: { steps: 8000 },
    workouts: [],
    syncedAt: date,
    clientUpdatedAt: SENT_AT,
  };
}

function jpegBytes(payload: string): Uint8Array {
  return new Uint8Array([0xff, 0xd8, 0xff, 0xe0, ...new TextEncoder().encode(payload), 0xff, 0xd9]);
}

async function putPhoto(apiKey: string, mealId: string, index: number, bytes: Uint8Array): Promise<string> {
  const response = await SELF.fetch(`${BASE_URL}/v1/meals/${mealId}/photos/${index}`, {
    method: 'PUT',
    headers: { ...authHeaders(apiKey), 'Content-Type': 'image/jpeg' },
    body: bytes,
  });
  if (response.status !== 200) {
    throw new Error(`put photo failed: ${response.status} ${await response.text()}`);
  }
  const body = await readJson<{ sha256: string }>(response);
  return body.sha256;
}

function exportRequest(apiKey: string, query = ''): Promise<Response> {
  return SELF.fetch(`${BASE_URL}/v1/export${query}`, { headers: authHeaders(apiKey) });
}

async function exportOf(apiKey: string, query = ''): Promise<{ body: ExportEnvelope; text: string }> {
  const response = await exportRequest(apiKey, query);
  if (response.status !== 200) {
    throw new Error(`export failed: ${response.status} ${await response.text()}`);
  }
  const text = await response.text();
  return { body: JSON.parse(text) as ExportEnvelope, text };
}

/** 一套完整数据（含一张照片）。 */
async function seedFull(apiKey: string): Promise<{ mealId: string; photoBytes: Uint8Array }> {
  const mealId = crypto.randomUUID();
  await pushOk(apiKey, {
    meals: [mealEntry(mealId, '2026-10-27', '牛肉面')],
    weights: [weightEntry(crypto.randomUUID(), '2026-10-27T07:00:00Z', 72.5)],
    journals: [journalEntry(crypto.randomUUID(), '2026-10-27', '今天状态不错')],
    advices: [adviceEntry(crypto.randomUUID(), '2026-10-27', 'journal', '多吃蔬菜')],
    healthSnapshots: [snapshotEntry(crypto.randomUUID(), '2026-10-27T04:00:00Z')],
    workouts: [workoutEntry(crypto.randomUUID(), '2026-10-27T08:00:00Z')],
  });
  const photoBytes = jpegBytes(`export-photo-${mealId}`);
  await putPhoto(apiKey, mealId, 0, photoBytes);
  return { mealId, photoBytes };
}

/* ------------------------------------------------------------------ *
 * 1. 鉴权与 scope
 * ------------------------------------------------------------------ */

describe('GET /v1/export：鉴权与 scope', () => {
  it('无 token → 401', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/export`);
    expect(response.status).toBe(401);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('unauthorized');
  });

  it('设备 key（read:self）可导出，envelope 字段齐全', async () => {
    const device = await registerDevice();
    await seedFull(device.apiKey);

    const { body } = await exportOf(device.apiKey);
    expect(body.schemaVersion).toBe(1);
    expect(body.timeZone).toBe('UTC');
    expect(body.businessDayBoundaryHour).toBe(4);
    expect(Number.isNaN(Date.parse(body.generatedAt))).toBe(false);
    expect(body).not.toHaveProperty('page');
  });

  it('client key 有全部读 scope → 200', async () => {
    const device = await registerDevice();
    await seedFull(device.apiKey);
    const client = await createClient(device.apiKey, { name: 'full-reader', scopes: ALL_READ_SCOPES });

    const response = await exportRequest(client.apiKey);
    expect(response.status).toBe(200);
  });

  it('client key 缺任一读 scope → 403（例如没有 read:photos）', async () => {
    const device = await registerDevice();
    const withoutPhotos = await createClient(device.apiKey, {
      name: 'no-photos',
      scopes: ALL_READ_SCOPES.filter((scope) => scope !== 'read:photos'),
    });
    const withoutHealth = await createClient(device.apiKey, {
      name: 'no-health',
      scopes: ALL_READ_SCOPES.filter((scope) => scope !== 'read:health'),
    });

    for (const [label, apiKey] of [
      ['no-photos', withoutPhotos.apiKey],
      ['no-health', withoutHealth.apiKey],
    ] as const) {
      const response = await exportRequest(apiKey);
      expect(response.status, label).toBe(403);
      const body = await readJson<ApiErrorBody>(response);
      expect(body.code, label).toBe('forbidden');
      expect(JSON.stringify(body), label).not.toContain(apiKey);
    }
  });

  it('设备 key 缺 read:self → 403', async () => {
    const deviceKey = 'fjdev_export_without_read_self_0001';
    await insertDeviceWithScopes({ apiKey: deviceKey, scopes: ['sync:write'] });
    expect((await exportRequest(deviceKey)).status).toBe(403);
  });
});

/* ------------------------------------------------------------------ *
 * 2. 内容
 * ------------------------------------------------------------------ */

describe('GET /v1/export：内容', () => {
  it('空账户导出全部为空数组', async () => {
    const device = await registerDevice();
    const { body } = await exportOf(device.apiKey);
    expect(body.data).toEqual({
      meals: [],
      weights: [],
      journals: [],
      advices: [],
      healthSnapshots: [],
      workouts: [],
    });
  });

  it('各实体字段齐全（meals 带 items/photos 元数据）', async () => {
    const device = await registerDevice();
    const { mealId, photoBytes } = await seedFull(device.apiKey);

    const { body } = await exportOf(device.apiKey);
    expect(body.data.meals).toHaveLength(1);
    const meal = body.data.meals[0];
    expect(meal?.id).toBe(mealId);
    expect(meal?.name).toBe('牛肉面');
    expect(meal?.items).toHaveLength(1);
    expect(meal?.photos).toHaveLength(1);
    expect(meal?.photos[0]?.url).toBe(`/v1/meals/${mealId}/photos/0`);
    expect(meal?.photos[0]?.contentType).toBe('image/jpeg');
    expect(meal?.photos[0]?.sizeBytes).toBe(photoBytes.byteLength);
    expect(meal?.photos[0]?.sha256).toMatch(/^[0-9a-f]{64}$/);

    expect(body.data.weights[0]?.weightKg).toBe(72.5);
    expect(body.data.journals[0]?.text).toBe('今天状态不错');
    expect(body.data.advices[0]?.channel).toBe('journal');
    expect(body.data.healthSnapshots[0]?.healthKit).toEqual({ activeKcal: 400 });
    expect(body.data.healthSnapshots[0]?.garmin).toEqual({ steps: 8000 });
    expect(body.data.workouts).toHaveLength(1);
    expect(body.data.workouts[0]?.activityType).toBe('running');
  });

  it('默认不含凭据、account_id、R2 key 与照片二进制', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey, { name: 'reader', scopes: ALL_READ_SCOPES });
    const { photoBytes } = await seedFull(device.apiKey);

    const { text } = await exportOf(device.apiKey);
    const photoBase64 = btoa([...photoBytes].map((byte) => String.fromCharCode(byte)).join(''));

    for (const secret of [device.apiKey, client.apiKey, device.accountId, 'r2_key', 'r2Key', 'token_hash']) {
      expect(text, secret).not.toContain(secret);
    }
    expect(text).not.toContain('data:image');
    expect(text).not.toContain('base64');
    expect(text).not.toContain(photoBase64);
    expect(text).not.toContain('/meals/' + (text.match(/"id":"([^"]+)"/)?.[1] ?? 'x') + '/0/');
  });

  it('includePhotos=true 仍然不内联二进制（只给元数据 + URL）', async () => {
    const device = await registerDevice();
    const { photoBytes } = await seedFull(device.apiKey);

    const withFlag = await exportOf(device.apiKey, '?includePhotos=true');
    const without = await exportOf(device.apiKey);
    const photoBase64 = btoa([...photoBytes].map((byte) => String.fromCharCode(byte)).join(''));

    expect(withFlag.body.data.meals[0]?.photos).toEqual(without.body.data.meals[0]?.photos);
    expect(withFlag.text).not.toContain(photoBase64);
    expect(withFlag.text).not.toContain('data:image');
    expect(withFlag.body.data.meals[0]?.photos[0]?.url).toBe(
      `/v1/meals/${withFlag.body.data.meals[0]?.id ?? ''}/photos/0`,
    );
  });

  it('includeDeleted 默认 false：墓碑不出现，且没有 deletedAt 字段', async () => {
    const device = await registerDevice();
    const keptId = crypto.randomUUID();
    const deletedId = crypto.randomUUID();
    await pushOk(device.apiKey, {
      meals: [mealEntry(keptId, '2026-10-27'), mealEntry(deletedId, '2026-10-26')],
      journals: [journalEntry(crypto.randomUUID(), '2026-10-27', 'live')],
    });
    await pushOk(device.apiKey, {
      deletions: [{ entityType: 'meal', id: deletedId, clientUpdatedAt: '2026-10-27T13:00:00Z' }],
    });

    const { body } = await exportOf(device.apiKey);
    expect(body.data.meals.map((meal) => meal.id)).toEqual([keptId]);
    expect(body.data.meals[0]).not.toHaveProperty('deletedAt');
  });

  it('includeDeleted=true：包含墓碑并带 deletedAt', async () => {
    const device = await registerDevice();
    const keptId = crypto.randomUUID();
    const deletedId = crypto.randomUUID();
    await pushOk(device.apiKey, {
      meals: [mealEntry(keptId, '2026-10-27'), mealEntry(deletedId, '2026-10-26')],
    });
    await pushOk(device.apiKey, {
      deletions: [{ entityType: 'meal', id: deletedId, clientUpdatedAt: '2026-10-27T13:00:00Z' }],
    });

    const { body } = await exportOf(device.apiKey, '?includeDeleted=true');
    expect(body.data.meals.map((meal) => meal.id).sort()).toEqual([keptId, deletedId].sort());

    const deleted = body.data.meals.find((meal) => meal.id === deletedId);
    expect(deleted?.deletedAt).toBe('2026-10-27T13:00:00.000Z');
    const kept = body.data.meals.find((meal) => meal.id === keptId);
    expect(kept?.deletedAt).toBeNull();
  });

  it('includeDeleted/includePhotos 只接受 true|false，其他值 400', async () => {
    const device = await registerDevice();
    for (const query of ['?includeDeleted=yes', '?includeDeleted=1', '?includePhotos=maybe']) {
      const response = await exportRequest(device.apiKey, query);
      expect(response.status, query).toBe(400);
      expect((await readJson<ApiErrorBody>(response)).code, query).toBe('bad_request');
    }
    expect((await exportRequest(device.apiKey, '?includeDeleted=false&includePhotos=false')).status).toBe(200);
  });

  it('账户隔离：导出只包含自己账户的数据', async () => {
    const accountA = await registerDevice('iPhone-A');
    const accountB = await registerDevice('iPhone-B');
    const { mealId } = await seedFull(accountA.apiKey);
    await seedFull(accountB.apiKey);

    const { body, text } = await exportOf(accountB.apiKey);
    expect(body.data.meals.some((meal) => meal.id === mealId)).toBe(false);
    expect(body.data.meals).toHaveLength(1);
    expect(text).not.toContain(accountA.accountId);
    expect(text).not.toContain(mealId);
    expect(text).not.toContain(accountA.apiKey);
  });
});
