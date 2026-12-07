/**
 * Sprint 2B2B：只读列表/详情（`GET /v1/meals`、`/v1/meals/{id}`、`/v1/weights`、
 * `/v1/journals`、`/v1/advices`、`/v1/health-snapshots`、`/v1/workouts`）。
 *
 * 覆盖：鉴权/scope（设备 read:self、client 各 read:*）、列表排序与字段、照片元数据与相对 URL、
 *       详情 404 不泄露存在性、游标分页与非法参数、业务日/时间/channel 过滤、
 *       健康快照 JSON 解析与损坏降级、运动归属、账户隔离、响应不含 account_id/R2 key。
 * 断言只走 HTTP 面 + Miniflare D1；不打印完整 key。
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

const LIST_PATHS = [
  '/v1/meals',
  '/v1/weights',
  '/v1/journals',
  '/v1/advices',
  '/v1/health-snapshots',
  '/v1/workouts',
] as const;

const MISSING_MEAL_ID = '00000000-0000-4000-8000-0000000000ff';

interface Envelope<T> {
  schemaVersion: number;
  generatedAt: string;
  timeZone: string;
  businessDayBoundaryHour: number;
  data: T;
  page?: { limit: number; nextCursor: string | null };
}

interface FoodItemDto {
  id: string;
  name: string;
  calories: number;
  protein: number;
  carbs: number;
  fat: number;
  source: string | null;
}

interface MealPhotoDto {
  index: number;
  contentType: string;
  sizeBytes: number;
  sha256: string;
  url: string;
}

interface MealDto {
  id: string;
  occurredAt: string;
  businessDay: string;
  mealType: string;
  name: string;
  items: FoodItemDto[];
  photos: MealPhotoDto[];
  clientUpdatedAt: string;
  serverUpdatedAt: string;
  deletedAt?: string | null;
}

interface WeightDto {
  id: string;
  occurredAt: string;
  weightKg: number;
  clientUpdatedAt: string;
  serverUpdatedAt: string;
}

interface JournalDto {
  id: string;
  businessDay: string;
  date: string;
  text: string;
  clientUpdatedAt: string;
  serverUpdatedAt: string;
}

interface AdviceDto {
  id: string;
  businessDay: string;
  date: string;
  content: string;
  generatedAt: string;
  modelTag: string;
  channel: string;
}

interface WorkoutDto {
  id: string;
  uuid: string;
  activityType: string;
  durationMinutes: number;
  energyKcal: number | null;
  startAt: string;
  clientUpdatedAt: string;
  serverUpdatedAt: string;
}

interface HealthSnapshotDto {
  id: string;
  date: string;
  healthKit: Record<string, unknown> | null;
  garmin: Record<string, unknown> | null;
  workouts: WorkoutDto[];
  syncedAt: string;
  clientUpdatedAt: string;
  serverUpdatedAt: string;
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

function get(path: string, apiKey: string): Promise<Response> {
  return SELF.fetch(`${BASE_URL}${path}`, { headers: authHeaders(apiKey) });
}

function getAnonymous(path: string): Promise<Response> {
  return SELF.fetch(`${BASE_URL}${path}`);
}

async function listOf<T>(path: string, apiKey: string): Promise<Envelope<T[]>> {
  const response = await get(path, apiKey);
  if (response.status !== 200) {
    throw new Error(`GET ${path} failed: ${response.status} ${await response.text()}`);
  }
  return readJson<Envelope<T[]>>(response);
}

async function detailOf(apiKey: string, mealId: string): Promise<Envelope<MealDto>> {
  const response = await get(`/v1/meals/${mealId}`, apiKey);
  if (response.status !== 200) {
    throw new Error(`detail failed: ${response.status} ${await response.text()}`);
  }
  return readJson<Envelope<MealDto>>(response);
}

function mealEntry(
  id: string,
  businessDay: string,
  options: { name?: string; items?: number; businessDayClientUpdate?: string } = {},
): Record<string, unknown> {
  const name = options.name ?? `meal-${businessDay}`;
  const itemCount = options.items ?? 2;
  return {
    id,
    occurredAt: `${businessDay}T10:00:00Z`,
    businessDay,
    mealType: 'lunch',
    name,
    items: Array.from({ length: itemCount }, (_, index) => ({
      id: crypto.randomUUID(),
      name: `${name}-item-${index}`,
      calories: 100 + index,
      protein: 10,
      carbs: 20,
      fat: 30,
      source: index === 0 ? 'official' : null,
    })),
    photos: [],
    clientUpdatedAt: options.businessDayClientUpdate ?? `${businessDay}T11:00:00Z`,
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

function snapshotEntry(
  id: string,
  date: string,
  options: {
    healthKit?: Record<string, unknown> | null;
    garmin?: Record<string, unknown> | null;
    workouts?: Record<string, unknown>[];
  } = {},
): Record<string, unknown> {
  return {
    id,
    date,
    healthKit: options.healthKit ?? null,
    garmin: options.garmin ?? null,
    workouts: options.workouts ?? [],
    syncedAt: date,
    clientUpdatedAt: SENT_AT,
  };
}

function jpegBytes(payload: string): Uint8Array {
  return new Uint8Array([0xff, 0xd8, 0xff, 0xe0, ...new TextEncoder().encode(payload), 0xff, 0xd9]);
}

/** 独立实现（不复用 src），用于断言照片摘要。 */
async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', bytes);
  return [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, '0')).join('');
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

/** 测试侧独立的 base64url 编码（不依赖 Node 的 Buffer）。 */
function base64Url(text: string): string {
  const bytes = new TextEncoder().encode(text);
  let binary = '';
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

async function rows<T>(sql: string, params: readonly (string | number)[] = []): Promise<T[]> {
  const { results } = await env.DB.prepare(sql).bind(...params).all<T>();
  return results ?? [];
}

/* ------------------------------------------------------------------ *
 * 1. 鉴权与 scope
 * ------------------------------------------------------------------ */

describe('读取：鉴权与 scope', () => {
  it('无 token 一律 401', async () => {
    for (const path of [...LIST_PATHS, `/v1/meals/${MISSING_MEAL_ID}`]) {
      const response = await getAnonymous(path);
      expect(response.status, path).toBe(401);
      const body = await readJson<ApiErrorBody>(response);
      expect(body.code, path).toBe('unauthorized');
    }
  });

  it('设备 key（read:self）可读全部列表端点', async () => {
    const device = await registerDevice();
    for (const path of LIST_PATHS) {
      const response = await get(path, device.apiKey);
      expect(response.status, path).toBe(200);
      const body = await readJson<Envelope<unknown[]>>(response);
      expect(body.data, path).toEqual([]);
      expect(body.page, path).toEqual({ limit: 100, nextCursor: null });
    }
  });

  it('设备 key 缺 read:self → 403（scope 不足）', async () => {
    const deviceKey = 'fjdev_limited_without_read_self_0001';
    await insertDeviceWithScopes({ apiKey: deviceKey, scopes: ['sync:write'] });
    for (const path of LIST_PATHS) {
      const response = await get(path, deviceKey);
      expect(response.status, path).toBe(403);
      const body = await readJson<ApiErrorBody>(response);
      expect(body.code, path).toBe('forbidden');
      expect(JSON.stringify(body)).not.toContain(deviceKey);
    }
  });

  it('client key 只有 read:meals → 仅 meals 列表/详情可用', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey, { name: 'meals-reader', scopes: ['read:meals'] });

    expect((await get('/v1/meals', client.apiKey)).status).toBe(200);
    // 详情：不存在 → 404（不是 403，说明 scope 已通过）。
    expect((await get(`/v1/meals/${MISSING_MEAL_ID}`, client.apiKey)).status).toBe(404);

    for (const path of ['/v1/weights', '/v1/journals', '/v1/advices', '/v1/health-snapshots', '/v1/workouts']) {
      const response = await get(path, client.apiKey);
      expect(response.status, path).toBe(403);
      expect((await readJson<ApiErrorBody>(response)).code, path).toBe('forbidden');
    }
  });

  it('client key read:health → weights/health-snapshots/workouts 可用，meals 403', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey, { name: 'health-reader', scopes: ['read:health'] });

    for (const path of ['/v1/weights', '/v1/health-snapshots', '/v1/workouts']) {
      expect((await get(path, client.apiKey)).status, path).toBe(200);
    }
    for (const path of ['/v1/meals', '/v1/journals', '/v1/advices']) {
      expect((await get(path, client.apiKey)).status, path).toBe(403);
    }
  });

  it('client key read:journal / read:advice 分别只放行自己的端点', async () => {
    const device = await registerDevice();
    const journalReader = await createClient(device.apiKey, { name: 'journal', scopes: ['read:journal'] });
    const adviceReader = await createClient(device.apiKey, { name: 'advice', scopes: ['read:advice'] });

    expect((await get('/v1/journals', journalReader.apiKey)).status).toBe(200);
    expect((await get('/v1/advices', journalReader.apiKey)).status).toBe(403);

    expect((await get('/v1/advices', adviceReader.apiKey)).status).toBe(200);
    expect((await get('/v1/journals', adviceReader.apiKey)).status).toBe(403);
  });

  it('读取响应包含统一 envelope 字段', async () => {
    const device = await registerDevice();
    const body = await listOf<MealDto>('/v1/meals', device.apiKey);
    expect(body.schemaVersion).toBe(1);
    expect(body.timeZone).toBe('UTC');
    expect(body.businessDayBoundaryHour).toBe(4);
    expect(Number.isNaN(Date.parse(body.generatedAt))).toBe(false);
  });
});

/* ------------------------------------------------------------------ *
 * 2. meals 列表与详情
 * ------------------------------------------------------------------ */

describe('GET /v1/meals 与 /v1/meals/{id}', () => {
  it('列表按 businessDay DESC、id DESC 排序，含按 position 排好序的 items', async () => {
    const device = await registerDevice();
    const ids = [crypto.randomUUID(), crypto.randomUUID(), crypto.randomUUID()];
    await pushOk(device.apiKey, {
      meals: [
        mealEntry(ids[0], '2026-10-25', { name: 'day-25' }),
        mealEntry(ids[1], '2026-10-27', { name: 'day-27' }),
        mealEntry(ids[2], '2026-10-26', { name: 'day-26' }),
      ],
    });

    const body = await listOf<MealDto>('/v1/meals', device.apiKey);
    expect(body.data.map((meal) => meal.businessDay)).toEqual(['2026-10-27', '2026-10-26', '2026-10-25']);

    const first = body.data[0];
    expect(first.name).toBe('day-27');
    expect(first.items.map((item) => item.name)).toEqual(['day-27-item-0', 'day-27-item-1']);
    expect(first.items[0]).toEqual({
      id: expect.any(String),
      name: 'day-27-item-0',
      calories: 100,
      protein: 10,
      carbs: 20,
      fat: 30,
      source: 'official',
    });
    expect(first.items[1].source).toBeNull();
    expect(first.clientUpdatedAt).toBe('2026-10-27T11:00:00.000Z');
    expect(Number.isNaN(Date.parse(first.serverUpdatedAt))).toBe(false);
    expect(first).not.toHaveProperty('accountId');
    expect(first).not.toHaveProperty('deletedAt');
    expect(JSON.stringify(body)).not.toContain(device.accountId);
  });

  it('详情返回 items + photos 元数据与相对 URL（不含 R2 key）', async () => {
    const device = await registerDevice();
    const mealId = crypto.randomUUID();
    await pushOk(device.apiKey, { meals: [mealEntry(mealId, '2026-10-27')] });

    const firstBytes = jpegBytes('first-photo');
    const secondBytes = jpegBytes('second-photo');
    await putPhoto(device.apiKey, mealId, 0, firstBytes);
    await putPhoto(device.apiKey, mealId, 1, secondBytes);

    const response = await get(`/v1/meals/${mealId}`, device.apiKey);
    expect(response.status).toBe(200);
    const text = await response.text();
    const body = JSON.parse(text) as Envelope<MealDto>;

    // 详情也是 envelope，但没有分页信息。
    expect(body.schemaVersion).toBe(1);
    expect(body.page).toBeUndefined();
    expect(body.data.id).toBe(mealId);
    expect(body.data.items).toHaveLength(2);
    expect(body.data.photos.map((photo) => photo.index)).toEqual([0, 1]);
    expect(body.data.photos[0]).toEqual({
      index: 0,
      contentType: 'image/jpeg',
      sizeBytes: firstBytes.byteLength,
      sha256: await sha256Hex(firstBytes),
      url: `/v1/meals/${mealId}/photos/0`,
    });
    expect(text).not.toContain('r2_key');
    expect(text).not.toContain('r2Key');
    expect(text).not.toContain(device.accountId);
    expect(text).not.toContain(`${mealId}/0/`);
  });

  it('列表与详情一致：同一条 meal 的 items/photos 相同', async () => {
    const device = await registerDevice();
    const mealId = crypto.randomUUID();
    await pushOk(device.apiKey, { meals: [mealEntry(mealId, '2026-10-27')] });
    await putPhoto(device.apiKey, mealId, 0, jpegBytes('one'));

    const list = await listOf<MealDto>('/v1/meals', device.apiKey);
    const detail = await detailOf(device.apiKey, mealId);
    expect(detail.data).toEqual(list.data[0]);
  });

  it('软删的 meal 不在列表里，详情 404', async () => {
    const device = await registerDevice();
    const keptId = crypto.randomUUID();
    const deletedId = crypto.randomUUID();
    await pushOk(device.apiKey, {
      meals: [mealEntry(keptId, '2026-10-27'), mealEntry(deletedId, '2026-10-26')],
    });
    await pushOk(device.apiKey, {
      deletions: [{ entityType: 'meal', id: deletedId, clientUpdatedAt: '2026-10-27T13:00:00Z' }],
    });

    const body = await listOf<MealDto>('/v1/meals', device.apiKey);
    expect(body.data.map((meal) => meal.id)).toEqual([keptId]);
    expect((await get(`/v1/meals/${deletedId}`, device.apiKey)).status).toBe(404);
  });

  it('详情 404 不泄露存在性：跨账户与不存在返回同一错误体', async () => {
    const accountA = await registerDevice('iPhone-A');
    const accountB = await registerDevice('iPhone-B');
    const mealOfB = crypto.randomUUID();
    await pushOk(accountB.apiKey, { meals: [mealEntry(mealOfB, '2026-10-27')] });

    const crossAccount = await get(`/v1/meals/${mealOfB}`, accountA.apiKey);
    const unknown = await get(`/v1/meals/${crypto.randomUUID()}`, accountA.apiKey);
    expect(crossAccount.status).toBe(404);
    expect(unknown.status).toBe(404);

    const crossBody = await readJson<ApiErrorBody>(crossAccount);
    const unknownBody = await readJson<ApiErrorBody>(unknown);
    expect(crossBody.code).toBe('not_found');
    expect(crossBody.code).toBe(unknownBody.code);
    expect(crossBody.message).toBe(unknownBody.message);
    expect(JSON.stringify(crossBody)).not.toContain(mealOfB);
    expect(JSON.stringify(crossBody)).not.toContain(accountB.accountId);

    // B 自己仍然能读到。
    expect((await get(`/v1/meals/${mealOfB}`, accountB.apiKey)).status).toBe(200);
  });

  it('空账户返回 200 + data: []', async () => {
    const device = await registerDevice();
    const body = await listOf<MealDto>('/v1/meals', device.apiKey);
    expect(body.data).toEqual([]);
    expect(body.page).toEqual({ limit: 100, nextCursor: null });
  });
});

/* ------------------------------------------------------------------ *
 * 3. 分页
 * ------------------------------------------------------------------ */

describe('游标分页', () => {
  const DAYS = ['2026-10-21', '2026-10-22', '2026-10-23', '2026-10-24', '2026-10-25'];

  async function seedDays(apiKey: string): Promise<void> {
    await pushOk(apiKey, { meals: DAYS.map((day) => mealEntry(crypto.randomUUID(), day)) });
  }

  it('limit + cursor 逐页返回，最后一页 nextCursor 为 null', async () => {
    const device = await registerDevice();
    await seedDays(device.apiKey);

    const all = await listOf<MealDto>('/v1/meals', device.apiKey);
    expect(all.data).toHaveLength(5);

    const first = await listOf<MealDto>('/v1/meals?limit=2', device.apiKey);
    expect(first.data).toHaveLength(2);
    expect(first.page?.limit).toBe(2);
    expect(first.data[0].businessDay).toBe('2026-10-25');
    const cursor1 = first.page?.nextCursor;
    expect(typeof cursor1).toBe('string');

    const second = await listOf<MealDto>(`/v1/meals?limit=2&cursor=${encodeURIComponent(cursor1 ?? '')}`, device.apiKey);
    expect(second.data).toHaveLength(2);
    expect(second.data[0].businessDay).toBe('2026-10-23');
    const cursor2 = second.page?.nextCursor;
    expect(typeof cursor2).toBe('string');

    const third = await listOf<MealDto>(`/v1/meals?limit=2&cursor=${encodeURIComponent(cursor2 ?? '')}`, device.apiKey);
    expect(third.data).toHaveLength(1);
    expect(third.data[0].businessDay).toBe('2026-10-21');
    expect(third.page?.nextCursor).toBeNull();

    // 三页拼接与一次性读到底的顺序一致（不重复/不跳条）。
    expect([...first.data, ...second.data, ...third.data].map((meal) => meal.id)).toEqual(
      all.data.map((meal) => meal.id),
    );
  });

  it('limit 边界：1 与 200 可用，0/201/非数字/负号 400', async () => {
    const device = await registerDevice();
    await seedDays(device.apiKey);

    expect((await get('/v1/meals?limit=1', device.apiKey)).status).toBe(200);
    expect((await get('/v1/meals?limit=200', device.apiKey)).status).toBe(200);
    for (const value of ['0', '201', 'abc', '-1', '1.5', '1000']) {
      const response = await get(`/v1/meals?limit=${value}`, device.apiKey);
      expect(response.status, value).toBe(400);
      const body = await readJson<ApiErrorBody>(response);
      expect(body.code, value).toBe('bad_request');
      expect(body.message, value).toContain('limit');
      expect(body.message, value).not.toContain(value);
    }
  });

  it('空 cursor 视为首页；非法 cursor / 跨端点 cursor 一律 400', async () => {
    const device = await registerDevice();
    await seedDays(device.apiKey);
    await pushOk(device.apiKey, { weights: [weightEntry(crypto.randomUUID(), '2026-10-27T07:00:00Z', 70)] });

    const noCursor = await get('/v1/meals?cursor=', device.apiKey);
    expect(noCursor.status).toBe(200);

    const mealsPage = await listOf<MealDto>('/v1/meals?limit=1', device.apiKey);
    const mealsCursor = mealsPage.page?.nextCursor ?? '';

    // meals 的游标不能用于 weights（绑定了资源类型）。
    const crossKind = await get(`/v1/weights?cursor=${encodeURIComponent(mealsCursor)}`, device.apiKey);
    expect(crossKind.status).toBe(400);
    expect((await readJson<ApiErrorBody>(crossKind)).code).toBe('bad_request');

    // 伪造/损坏的游标：非 base64url、合法 base64 但形状错、超长。
    const forged = base64Url('{"v":1,"t":"meals","k":"2026-10-25","id":"x"}');
    const malformed = base64Url('not-json');
    for (const cursor of ['***', forged.slice(0, -2), malformed, 'a'.repeat(600)]) {
      const response = await get(`/v1/meals?cursor=${encodeURIComponent(cursor)}`, device.apiKey);
      expect(response.status, cursor).toBe(400);
    }
  });

  it('weights 分页用 occurredAt 排序键', async () => {
    const device = await registerDevice();
    const ids = [crypto.randomUUID(), crypto.randomUUID(), crypto.randomUUID()];
    await pushOk(device.apiKey, {
      weights: [
        weightEntry(ids[0], '2026-10-25T07:00:00Z', 70),
        weightEntry(ids[1], '2026-10-27T07:00:00Z', 72),
        weightEntry(ids[2], '2026-10-26T07:00:00Z', 71),
      ],
    });

    const first = await listOf<WeightDto>('/v1/weights?limit=2', device.apiKey);
    expect(first.data.map((weight) => weight.weightKg)).toEqual([72, 71]);
    const cursor = first.page?.nextCursor ?? '';
    const second = await listOf<WeightDto>(`/v1/weights?limit=2&cursor=${encodeURIComponent(cursor)}`, device.apiKey);
    expect(second.data.map((weight) => weight.weightKg)).toEqual([70]);
    expect(second.page?.nextCursor).toBeNull();
  });

  it('journals / advices / health-snapshots / workouts 都支持 limit+cursor', async () => {
    const device = await registerDevice();
    const days = ['2026-10-24', '2026-10-25', '2026-10-26'];
    await pushOk(device.apiKey, {
      journals: days.map((day) => journalEntry(crypto.randomUUID(), day, `journal-${day}`)),
      advices: days.map((day) => adviceEntry(crypto.randomUUID(), day, 'journal', `advice-${day}`)),
      healthSnapshots: days.map((day) => snapshotEntry(crypto.randomUUID(), `${day}T04:00:00Z`)),
      workouts: days.map((day) => workoutEntry(crypto.randomUUID(), `${day}T08:00:00Z`)),
    });

    for (const path of ['/v1/journals', '/v1/advices', '/v1/health-snapshots', '/v1/workouts']) {
      const first = await listOf<{ id: string }>(`${path}?limit=2`, device.apiKey);
      expect(first.data.length, path).toBe(2);
      const cursor = first.page?.nextCursor ?? '';
      expect(typeof first.page?.nextCursor, path).toBe('string');
      const second = await listOf<{ id: string }>(`${path}?limit=2&cursor=${encodeURIComponent(cursor)}`, device.apiKey);
      expect(second.data.length, path).toBe(1);
      expect(second.page?.nextCursor, path).toBeNull();
    }
  });
});

/* ------------------------------------------------------------------ *
 * 4. 过滤
 * ------------------------------------------------------------------ */

describe('过滤参数', () => {
  it('meals：businessDayFrom/businessDayTo（to 排他）', async () => {
    const device = await registerDevice();
    const ids = ['2026-10-25', '2026-10-26', '2026-10-27'].map(() => crypto.randomUUID());
    await pushOk(device.apiKey, {
      meals: ['2026-10-25', '2026-10-26', '2026-10-27'].map((day, index) => mealEntry(ids[index] ?? '', day)),
    });

    const from = await listOf<MealDto>('/v1/meals?businessDayFrom=2026-10-26', device.apiKey);
    expect(from.data.map((meal) => meal.businessDay)).toEqual(['2026-10-27', '2026-10-26']);

    const to = await listOf<MealDto>('/v1/meals?businessDayTo=2026-10-27', device.apiKey);
    expect(to.data.map((meal) => meal.businessDay)).toEqual(['2026-10-26', '2026-10-25']);

    const both = await listOf<MealDto>(
      '/v1/meals?businessDayFrom=2026-10-26&businessDayTo=2026-10-27',
      device.apiKey,
    );
    expect(both.data.map((meal) => meal.businessDay)).toEqual(['2026-10-26']);

    const empty = await listOf<MealDto>(
      '/v1/meals?businessDayFrom=2026-10-27&businessDayTo=2026-10-26',
      device.apiKey,
    );
    expect(empty.data).toEqual([]);
  });

  it('非法业务日 → 400（不存在的日期同样拒绝）', async () => {
    const device = await registerDevice();
    for (const value of ['2026-13-01', '2026-02-30', '20261027', '2026-1-1', 'today']) {
      const response = await get(`/v1/meals?businessDayFrom=${encodeURIComponent(value)}`, device.apiKey);
      expect(response.status, value).toBe(400);
      expect((await readJson<ApiErrorBody>(response)).message, value).toContain('businessDayFrom');
      await get('/v1/meals', device.apiKey);
      const toResponse = await get(`/v1/meals?businessDayTo=${encodeURIComponent(value)}`, device.apiKey);
      expect(toResponse.status, value).toBe(400);
    }
  });

  it('weights：from 含、to 排他', async () => {
    const device = await registerDevice();
    await pushOk(device.apiKey, {
      weights: [
        weightEntry(crypto.randomUUID(), '2026-10-25T07:00:00Z', 70),
        weightEntry(crypto.randomUUID(), '2026-10-26T07:00:00Z', 71),
        weightEntry(crypto.randomUUID(), '2026-10-27T07:00:00Z', 72),
      ],
    });

    const from = await listOf<WeightDto>('/v1/weights?from=2026-10-26T07:00:00Z', device.apiKey);
    expect(from.data.map((weight) => weight.weightKg)).toEqual([72, 71]);

    const to = await listOf<WeightDto>('/v1/weights?to=2026-10-27T07:00:00Z', device.apiKey);
    expect(to.data.map((weight) => weight.weightKg)).toEqual([71, 70]);

    const between = await listOf<WeightDto>(
      '/v1/weights?from=2026-10-26T00:00:00Z&to=2026-10-27T00:00:00Z',
      device.apiKey,
    );
    expect(between.data.map((weight) => weight.weightKg)).toEqual([71]);
  });

  it('非法 from/to → 400', async () => {
    const device = await registerDevice();
    for (const value of ['2026-10-26', 'yesterday', '2026-10-26T25:00:00Z', '2026-10-26T07:00:00']) {
      expect((await get(`/v1/weights?from=${encodeURIComponent(value)}`, device.apiKey)).status, value).toBe(400);
      expect((await get(`/v1/workouts?to=${encodeURIComponent(value)}`, device.apiKey)).status, value).toBe(400);
    }
  });

  it('advices：channel=journal|exercise，其他值 400', async () => {
    const device = await registerDevice();
    await pushOk(device.apiKey, {
      advices: [
        adviceEntry(crypto.randomUUID(), '2026-10-26', 'journal', 'j-26'),
        adviceEntry(crypto.randomUUID(), '2026-10-26', 'exercise', 'e-26'),
        adviceEntry(crypto.randomUUID(), '2026-10-27', 'journal', 'j-27'),
      ],
    });

    const journal = await listOf<AdviceDto>('/v1/advices?channel=journal', device.apiKey);
    expect(journal.data.map((advice) => advice.content)).toEqual(['j-27', 'j-26']);
    expect(journal.data.every((advice) => advice.channel === 'journal')).toBe(true);

    const exercise = await listOf<AdviceDto>('/v1/advices?channel=exercise', device.apiKey);
    expect(exercise.data.map((advice) => advice.content)).toEqual(['e-26']);

    const invalid = await get('/v1/advices?channel=daily', device.apiKey);
    expect(invalid.status).toBe(400);
    expect((await readJson<ApiErrorBody>(invalid)).message).toContain('channel');
  });

  it('journals：业务日过滤 + 排序 + 字段', async () => {
    const device = await registerDevice();
    await pushOk(device.apiKey, {
      journals: [
        journalEntry(crypto.randomUUID(), '2026-10-25', 'a'),
        journalEntry(crypto.randomUUID(), '2026-10-26', 'b'),
        journalEntry(crypto.randomUUID(), '2026-10-27', 'c'),
      ],
    });

    const body = await listOf<JournalDto>('/v1/journals', device.apiKey);
    expect(body.data.map((journal) => journal.text)).toEqual(['c', 'b', 'a']);
    expect(body.data[0].date).toBe('2026-10-27T04:00:00.000Z');
    expect(body.data[0].businessDay).toBe('2026-10-27');
    expect(body.data[0].clientUpdatedAt).toBe('2026-10-27T12:00:00.000Z');

    const filtered = await listOf<JournalDto>('/v1/journals?businessDayFrom=2026-10-26', device.apiKey);
    expect(filtered.data.map((journal) => journal.text)).toEqual(['c', 'b']);
  });
});

/* ------------------------------------------------------------------ *
 * 5. 健康快照与运动
 * ------------------------------------------------------------------ */

describe('GET /v1/health-snapshots 与 /v1/workouts', () => {
  it('healthKit / garmin 解析为对象，缺失为 null', async () => {
    const device = await registerDevice();
    await pushOk(device.apiKey, {
      healthSnapshots: [
        snapshotEntry(crypto.randomUUID(), '2026-10-26T04:00:00Z', {
          healthKit: { activeKcal: 400, sleepMinutes: 420 },
          garmin: { steps: 8000, hrvLastNightAvg: 51 },
        }),
        snapshotEntry(crypto.randomUUID(), '2026-10-27T04:00:00Z'),
      ],
    });

    const body = await listOf<HealthSnapshotDto>('/v1/health-snapshots', device.apiKey);
    expect(body.data).toHaveLength(2);
    const newest = body.data[0];
    expect(newest.date).toBe('2026-10-27T04:00:00.000Z');
    expect(newest.healthKit).toBeNull();
    expect(newest.garmin).toBeNull();

    const older = body.data[1];
    expect(older.healthKit).toEqual({ activeKcal: 400, sleepMinutes: 420 });
    expect(older.garmin).toEqual({ steps: 8000, hrvLastNightAvg: 51 });
    expect(older).not.toHaveProperty('accountId');
    expect(JSON.stringify(body)).not.toContain('healthkit_json');
    expect(JSON.stringify(body)).not.toContain('garmin_json');
  });

  it('损坏的 healthkit_json 降级为 null，不 500', async () => {
    const device = await registerDevice();
    const snapshotId = crypto.randomUUID();
    await pushOk(device.apiKey, {
      healthSnapshots: [
        snapshotEntry(snapshotId, '2026-10-26T04:00:00Z', { healthKit: { activeKcal: 1 }, garmin: { steps: 2 } }),
      ],
    });
    await env.DB.prepare('UPDATE health_snapshots SET healthkit_json = ?, garmin_json = ? WHERE account_id = ? AND id = ?')
      .bind('{not-json', '[]', device.accountId, snapshotId)
      .run();

    const response = await get('/v1/health-snapshots', device.apiKey);
    expect(response.status).toBe(200);
    const body = await readJson<Envelope<HealthSnapshotDto[]>>(response);
    expect(body.data[0].healthKit).toBeNull();
    expect(body.data[0].garmin).toBeNull();
  });

  it('快照内 workouts 按归属日挂到对应快照', async () => {
    const device = await registerDevice();
    const yesterdayWorkout = crypto.randomUUID();
    const todayWorkout = crypto.randomUUID();
    await pushOk(device.apiKey, {
      healthSnapshots: [
        snapshotEntry(crypto.randomUUID(), '2026-10-26T04:00:00Z'),
        snapshotEntry(crypto.randomUUID(), '2026-10-27T04:00:00Z'),
      ],
      workouts: [
        workoutEntry(yesterdayWorkout, '2026-10-26T08:00:00Z', 'cycling'),
        workoutEntry(todayWorkout, '2026-10-27T09:00:00Z', 'running'),
      ],
    });

    const body = await listOf<HealthSnapshotDto>('/v1/health-snapshots', device.apiKey);
    const today = body.data.find((snapshot) => snapshot.date.startsWith('2026-10-27'));
    const yesterday = body.data.find((snapshot) => snapshot.date.startsWith('2026-10-26'));
    expect(today?.workouts.map((workout) => workout.id)).toEqual([todayWorkout]);
    expect(yesterday?.workouts.map((workout) => workout.id)).toEqual([yesterdayWorkout]);
    expect(today?.workouts[0]?.activityType).toBe('running');
    expect(today?.workouts[0]?.energyKcal).toBe(320);
    expect(today?.workouts[0]?.startAt).toBe('2026-10-27T09:00:00.000Z');
  });

  it('workouts 列表按 startAt DESC 排序并支持 from/to', async () => {
    const device = await registerDevice();
    const ids = ['2026-10-25', '2026-10-26', '2026-10-27'].map(() => crypto.randomUUID());
    await pushOk(device.apiKey, {
      workouts: [
        workoutEntry(ids[0] ?? '', '2026-10-25T08:00:00Z', 'walking'),
        workoutEntry(ids[1] ?? '', '2026-10-26T08:00:00Z', 'cycling'),
        workoutEntry(ids[2] ?? '', '2026-10-27T08:00:00Z', 'running'),
      ],
    });

    const body = await listOf<WorkoutDto>('/v1/workouts', device.apiKey);
    expect(body.data.map((workout) => workout.activityType)).toEqual(['running', 'cycling', 'walking']);
    expect(body.data[0].uuid).toBe(ids[2]);
    expect(body.data[0]).not.toHaveProperty('accountId');
    expect(body.data[0]).not.toHaveProperty('snapshot_date_ms');

    const from = await listOf<WorkoutDto>('/v1/workouts?from=2026-10-26T00:00:00Z', device.apiKey);
    expect(from.data.map((workout) => workout.activityType)).toEqual(['running', 'cycling']);

    const to = await listOf<WorkoutDto>('/v1/workouts?to=2026-10-27T08:00:00Z', device.apiKey);
    expect(to.data.map((workout) => workout.activityType)).toEqual(['cycling', 'walking']);
  });

  it('其他账户的运动不会挂到本账户的快照上', async () => {
    const accountA = await registerDevice('iPhone-A');
    const accountB = await registerDevice('iPhone-B');
    await pushOk(accountA.apiKey, { healthSnapshots: [snapshotEntry(crypto.randomUUID(), '2026-10-27T04:00:00Z')] });
    const workoutOfB = crypto.randomUUID();
    await pushOk(accountB.apiKey, { workouts: [workoutEntry(workoutOfB, '2026-10-27T09:00:00Z')] });

    const body = await listOf<HealthSnapshotDto>('/v1/health-snapshots', accountA.apiKey);
    expect(body.data[0].workouts).toEqual([]);

    const workouts = await listOf<WorkoutDto>('/v1/workouts', accountA.apiKey);
    expect(workouts.data).toEqual([]);

    const workoutsOfB = await listOf<WorkoutDto>('/v1/workouts', accountB.apiKey);
    expect(workoutsOfB.data.map((workout) => workout.id)).toEqual([workoutOfB]);
  });
});

/* ------------------------------------------------------------------ *
 * 6. 账户隔离
 * ------------------------------------------------------------------ */

describe('账户隔离', () => {
  async function seedFull(apiKey: string): Promise<{ mealId: string }> {
    const mealId = crypto.randomUUID();
    await pushOk(apiKey, {
      meals: [mealEntry(mealId, '2026-10-27')],
      weights: [weightEntry(crypto.randomUUID(), '2026-10-27T07:00:00Z', 70)],
      journals: [journalEntry(crypto.randomUUID(), '2026-10-27', 'hello')],
      advices: [adviceEntry(crypto.randomUUID(), '2026-10-27', 'journal', 'advice')],
      healthSnapshots: [snapshotEntry(crypto.randomUUID(), '2026-10-27T04:00:00Z')],
      workouts: [workoutEntry(crypto.randomUUID(), '2026-10-27T08:00:00Z')],
    });
    await putPhoto(apiKey, mealId, 0, jpegBytes(`photo-${mealId}`));
    return { mealId };
  }

  it('B 看不到 A 的任何数据（6 个列表端点）', async () => {
    const accountA = await registerDevice('iPhone-A');
    const accountB = await registerDevice('iPhone-B');
    const { mealId } = await seedFull(accountA.apiKey);

    const mealsOfB = await listOf<{ id: string }>('/v1/meals', accountB.apiKey);
    expect(mealsOfB.data).toEqual([]);
    expect((await get(`/v1/meals/${mealId}`, accountB.apiKey)).status).toBe(404);

    for (const path of ['/v1/weights', '/v1/journals', '/v1/advices', '/v1/health-snapshots', '/v1/workouts']) {
      const body = await listOf<{ id: string }>(path, accountB.apiKey);
      expect(body.data, path).toEqual([]);
    }

    // A 自己全套都能读到。
    expect((await listOf<{ id: string }>('/v1/meals', accountA.apiKey)).data).toHaveLength(1);
    expect((await listOf<{ id: string }>('/v1/weights', accountA.apiKey)).data).toHaveLength(1);
  });

  it('query 里的 accountId 被忽略（只读当前账户）', async () => {
    const accountA = await registerDevice('iPhone-A');
    const accountB = await registerDevice('iPhone-B');
    await seedFull(accountA.apiKey);

    const response = await get(`/v1/meals?accountId=${accountB.accountId}`, accountB.apiKey);
    expect(response.status).toBe(200);
    const body = await readJson<Envelope<MealDto[]>>(response);
    expect(body.data).toEqual([]);

    const ownView = await listOf<MealDto>(`/v1/meals?accountId=${accountA.accountId}`, accountB.apiKey);
    expect(ownView.data).toEqual([]);
  });

  it('响应体不含 account_id、R2 key 或凭据', async () => {
    const device = await registerDevice();
    const { mealId } = await seedFull(device.apiKey);

    const detail = await get(`/v1/meals/${mealId}`, device.apiKey);
    const text = await detail.text();
    expect(text).not.toContain(device.accountId);
    expect(text).not.toContain(device.apiKey);
    expect(text).not.toContain('r2_key');
    expect(text).not.toContain(device.accountId);

    // 照片 D1 行里确实有 R2 key，但从不通过读取接口返回。
    const photoRows = await rows<{ r2_key: string }>('SELECT r2_key FROM photos WHERE account_id = ?', [
      device.accountId,
    ]);
    expect(photoRows).toHaveLength(1);
    expect(text).not.toContain(photoRows[0]?.r2_key ?? 'no-key');
  });
});
