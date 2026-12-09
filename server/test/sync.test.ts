/**
 * Sprint 2B1：`POST /v1/sync/push` 元数据上传。
 *
 * 覆盖：鉴权/scope、空批次、幂等、LWW、餐食父行 + 子行替换、自然键、
 *       软删除、账户隔离、批次/体积限制、错误不泄漏 key/正文。
 * 断言直接查 Miniflare 的 D1；不打印完整 key。
 */
import { env, SELF } from 'cloudflare:test';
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
  type RegisteredDevice,
} from './helpers';

const SENT_AT = '2026-10-27T12:00:01Z';
const T0 = Date.parse('2026-10-27T12:00:00Z');

interface SyncCounts {
  meals: number;
  weights: number;
  journals: number;
  advices: number;
  healthSnapshots: number;
  workouts: number;
  deletions: number;
}

interface SyncResponse {
  batchId: string;
  accepted: SyncCounts;
  skipped: number;
  conflicts: number;
  serverTime: string;
}

interface ChangesBody {
  meals: Record<string, unknown>[];
  weights: Record<string, unknown>[];
  journals: Record<string, unknown>[];
  advices: Record<string, unknown>[];
  healthSnapshots: Record<string, unknown>[];
  workouts: Record<string, unknown>[];
  deletions: Record<string, unknown>[];
}

function emptyChanges(): ChangesBody {
  return {
    meals: [],
    weights: [],
    journals: [],
    advices: [],
    healthSnapshots: [],
    workouts: [],
    deletions: [],
  };
}

function request(
  overrides: {
    batchId?: string;
    sentAt?: string;
    schemaVersion?: number;
    changes?: Partial<ChangesBody>;
  } = {},
): Record<string, unknown> {
  return {
    batchId: overrides.batchId ?? crypto.randomUUID().toUpperCase(),
    sentAt: overrides.sentAt ?? SENT_AT,
    schemaVersion: overrides.schemaVersion ?? 1,
    changes: { ...emptyChanges(), ...overrides.changes },
  };
}

function iso(offsetMs: number): string {
  return new Date(T0 + offsetMs).toISOString();
}

async function push(apiKey: string, body: unknown): Promise<Response> {
  return SELF.fetch(`${BASE_URL}/v1/sync/push`, {
    method: 'POST',
    headers: jsonHeaders(authHeaders(apiKey)),
    body: JSON.stringify(body),
  });
}

async function pushOk(apiKey: string, body: unknown): Promise<SyncResponse> {
  const response = await push(apiKey, body);
  if (response.status !== 200) {
    throw new Error(`push failed: ${response.status} ${await response.text()}`);
  }
  return readJson<SyncResponse>(response);
}

async function rows<T>(sql: string, params: readonly (string | number | null)[] = []): Promise<T[]> {
  const { results } = await env.DB.prepare(sql).bind(...params).all<T>();
  return results ?? [];
}

function foodItem(name: string, calories = 300): Record<string, unknown> {
  return {
    id: crypto.randomUUID(),
    name,
    calories,
    protein: 20,
    carbs: 30,
    fat: 10,
    source: 'official',
  };
}

function mealBody(
  id: string,
  options: {
    clientUpdatedAt?: string;
    name?: string;
    items?: Record<string, unknown>[];
    photos?: Record<string, unknown>[];
  } = {},
): Record<string, unknown> {
  return {
    id,
    occurredAt: '2026-10-27T10:30:00Z',
    businessDay: '2026-10-27',
    mealType: 'lunch',
    name: options.name ?? '牛肉面',
    items: options.items ?? [foodItem('牛肉面', 550)],
    photos: options.photos ?? [],
    clientUpdatedAt: options.clientUpdatedAt ?? iso(0),
  };
}

function weightBody(id: string, weightKg: number, clientUpdatedAt = iso(0)): Record<string, unknown> {
  return { id, occurredAt: '2026-10-27T07:00:00Z', weightKg, clientUpdatedAt };
}

function journalBody(id: string, text: string, clientUpdatedAt = iso(0), businessDay = '2026-10-27'): Record<string, unknown> {
  return { id, businessDay, date: '2026-10-27T04:00:00Z', text, clientUpdatedAt };
}

function adviceBody(
  id: string,
  channel: string,
  content: string,
  clientUpdatedAt = iso(0),
  businessDay = '2026-10-27',
): Record<string, unknown> {
  return {
    id,
    businessDay,
    date: '2026-10-27T04:00:00Z',
    content,
    generatedAt: '2026-10-27T05:00:00Z',
    modelTag: 'glm-4.7',
    channel,
    clientUpdatedAt,
  };
}

function workoutBody(id: string, durationMinutes = 32): Record<string, unknown> {
  return {
    id,
    uuid: id,
    activityType: 'running',
    durationMinutes,
    energyKcal: 280,
    startAt: '2026-10-27T07:00:00Z',
  };
}

function snapshotBody(
  id: string,
  options: {
    date?: string;
    clientUpdatedAt?: string;
    workouts?: Record<string, unknown>[];
  } = {},
): Record<string, unknown> {
  return {
    id,
    date: options.date ?? '2026-10-27T00:00:00Z',
    healthKit: {
      activeKcal: 620,
      restingKcal: 1650,
      sleepMinutes: 412,
      sleepStart: '2026-10-26T22:30:00Z',
      sleepEnd: '2026-10-27T06:30:00Z',
      avgHR: 68,
      hrvMS: 42,
      hrvSource: 'apple-sdnn',
    },
    garmin: {
      hrvLastNightAvg: 46,
      hrvWeeklyAvg: 44,
      hrvBaselineLow: 38,
      hrvBaselineHigh: 52,
      hrvMetric: 'RMSSD',
      bodyBatteryCurrent: 62,
      stressAvg: 31,
      sleepScore: 81,
      steps: 8421,
      hrvStatus: 'BALANCED',
      restingHeartRate: 54,
    },
    workouts: options.workouts ?? [],
    syncedAt: '2026-10-27T06:45:00Z',
    clientUpdatedAt: options.clientUpdatedAt ?? iso(0),
  };
}

function deletionBody(entityType: string, id: string, clientUpdatedAt = iso(5 * 60_000)): Record<string, unknown> {
  return { entityType, id, clientUpdatedAt };
}

async function countRows(table: string): Promise<number> {
  const row = await env.DB.prepare(`SELECT COUNT(*) AS total FROM ${table}`).first<{ total: number }>();
  return Number(row?.total ?? 0);
}

describe('POST /v1/sync/push 鉴权', () => {
  beforeEach(() => {
    resetRateLimits();
  });

  it('缺少 Authorization → 401', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/sync/push`, {
      method: 'POST',
      headers: jsonHeaders(),
      body: JSON.stringify(request()),
    });
    expect(response.status).toBe(401);
    const body = await readJson<ApiErrorBody>(response);
    expect(body.code).toBe('unauthorized');
    expect(body.requestId).toBeTruthy();
  });

  it('未知设备 key → 401，且响应不回显 key', async () => {
    const apiKey = `fjdev_${'z'.repeat(43)}`;
    const response = await push(apiKey, request());
    expect(response.status).toBe(401);
    const raw = await response.text();
    expect((JSON.parse(raw) as ApiErrorBody).code).toBe('unauthorized');
    expect(raw).not.toContain(apiKey);
  });

  it('client key 不能 push → 403', async () => {
    const device = await registerDevice();
    const client = await createClient(device.apiKey);
    const response = await push(client.apiKey, request());
    expect(response.status).toBe(403);
    const body = await readJson<ApiErrorBody>(response);
    expect(body.code).toBe('forbidden');
    expect(body.message).toContain('device key');
  });

  it('设备缺少 sync:write scope → 403', async () => {
    const apiKey = `fjdev_${'p'.repeat(43)}`;
    await insertDeviceWithScopes({ apiKey, scopes: ['read:self'] });
    const response = await push(apiKey, request());
    expect(response.status).toBe(403);
    const body = await readJson<ApiErrorBody>(response);
    expect(body.code).toBe('forbidden');
    expect(body.message).toContain('sync:write');
  });

  it('有效设备 key → 200，响应字段与同步契约一致', async () => {
    const device = await registerDevice();
    const payload = request();
    const body = await pushOk(device.apiKey, payload);

    expect(body.batchId).toBe(payload.batchId);
    expect(body.accepted).toEqual({
      meals: 0,
      weights: 0,
      journals: 0,
      advices: 0,
      healthSnapshots: 0,
      workouts: 0,
      deletions: 0,
    });
    expect(body.skipped).toBe(0);
    expect(body.conflicts).toBe(0);
    expect(body.serverTime).toMatch(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/);
    expect(Number.isNaN(Date.parse(body.serverTime))).toBe(false);

    const batchRows = await rows<{ account_id: string; batch_id: string }>(
      'SELECT account_id, batch_id FROM sync_batches',
    );
    expect(batchRows).toHaveLength(1);
    expect(batchRows[0]?.account_id).toBe(device.accountId);
    expect(batchRows[0]?.batch_id).toBe(payload.batchId);
  });
});

describe('幂等批次', () => {
  const account = async (): Promise<RegisteredDevice> => registerDevice();

  it('同一 batchId 重放不重复写，返回存储的同一响应', async () => {
    const device = await account();
    const mealId = crypto.randomUUID();
    const firstPayload = request({ changes: { meals: [mealBody(mealId, { name: 'first' })] } });
    const first = await pushOk(device.apiKey, firstPayload);

    expect(first.accepted.meals).toBe(1);
    expect(await countRows('meals')).toBe(1);

    // 同 batchId 但内容完全不同：幂等应返回首次响应，不写入新内容。
    const secondPayload = request({
      batchId: String(firstPayload.batchId),
      changes: { meals: [mealBody(crypto.randomUUID(), { name: 'second' })] },
    });
    const second = await pushOk(device.apiKey, secondPayload);

    expect(second).toEqual(first);
    expect(await countRows('meals')).toBe(1);
    expect(await countRows('sync_batches')).toBe(1);
  });

  it('空 changes 也写 sync_batches，重放返回相同响应', async () => {
    const device = await account();
    const payload = request();
    const first = await pushOk(device.apiKey, payload);
    const second = await pushOk(device.apiKey, payload);
    expect(second).toEqual(first);
    expect(await countRows('sync_batches')).toBe(1);
  });
});

describe('餐食：父行 + food_items 子行替换', () => {
  it('插入父行与按数组顺序的子行；photos 只校验不落表', async () => {
    const device = await registerDevice();
    const mealId = crypto.randomUUID();
    const first = foodItem('巨无霸', 550);
    const second = foodItem('薯条', 320);
    const body = await pushOk(
      device.apiKey,
      request({
        changes: {
          meals: [
            mealBody(mealId, {
              items: [first, second],
              photos: [
                { index: 0, contentType: 'image/jpeg', sizeBytes: 182344, sha256: 'a'.repeat(64) },
                { index: 1, contentType: 'image/jpeg', sizeBytes: 1000, sha256: '' },
              ],
            }),
          ],
        },
      }),
    );

    expect(body.accepted.meals).toBe(1);
    const mealRows = await rows<Record<string, unknown>>('SELECT * FROM meals');
    expect(mealRows).toHaveLength(1);
    expect(mealRows[0]?.id).toBe(mealId);
    expect(mealRows[0]?.account_id).toBe(device.accountId);
    expect(mealRows[0]?.business_day).toBe('2026-10-27');
    expect(mealRows[0]?.meal_type).toBe('lunch');
    expect(mealRows[0]?.occurred_at_ms).toBe(Date.parse('2026-10-27T10:30:00Z'));
    expect(mealRows[0]?.deleted_at_ms).toBeNull();

    const itemRows = await rows<Record<string, unknown>>(
      'SELECT * FROM food_items WHERE account_id = ? ORDER BY position',
      [device.accountId],
    );
    expect(itemRows).toHaveLength(2);
    expect(itemRows.map((row) => row.id)).toEqual([first.id, second.id]);
    expect(itemRows.map((row) => row.position)).toEqual([0, 1]);
    expect(itemRows[0]?.source).toBe('official');

    // 2B1 不写照片表。
    expect(await countRows('photos')).toBe(0);
  });

  it('再次 push 同 id 更新父行且不残留旧子行', async () => {
    const device = await registerDevice();
    const mealId = crypto.randomUUID();
    const oldItemA = foodItem('旧菜品 A');
    const oldItemB = foodItem('旧菜品 B');
    await pushOk(
      device.apiKey,
      request({ changes: { meals: [mealBody(mealId, { name: '旧名字', items: [oldItemA, oldItemB] })] } }),
    );
    const firstMealRows = await rows<Record<string, unknown>>('SELECT server_updated_at_ms FROM meals');
    const firstServerUpdatedAt = Number(firstMealRows[0]?.server_updated_at_ms);

    const newItem = foodItem('新菜品', 680);
    await new Promise((resolve) => setTimeout(resolve, 5));
    const second = await pushOk(
      device.apiKey,
      request({
        changes: {
          meals: [
            mealBody(mealId, {
              name: '新名字',
              items: [newItem],
              clientUpdatedAt: iso(10 * 60_000),
            }),
          ],
        },
      }),
    );

    expect(second.accepted.meals).toBe(1);
    const mealRows = await rows<Record<string, unknown>>('SELECT * FROM meals');
    expect(mealRows).toHaveLength(1);
    expect(mealRows[0]?.name).toBe('新名字');
    expect(Number(mealRows[0]?.client_updated_at_ms)).toBe(T0 + 10 * 60_000);
    expect(Number(mealRows[0]?.server_updated_at_ms)).toBeGreaterThan(firstServerUpdatedAt);

    const itemRows = await rows<Record<string, unknown>>(
      'SELECT * FROM food_items WHERE account_id = ? ORDER BY position',
      [device.accountId],
    );
    expect(itemRows).toHaveLength(1);
    expect(itemRows[0]?.id).toBe(newItem.id);
    expect(itemRows[0]?.position).toBe(0);
  });
});

describe('体重 / 小记 / 建议 / 健康快照 / 运动', () => {
  it('体重插入与更新', async () => {
    const device = await registerDevice();
    const id = crypto.randomUUID();
    await pushOk(device.apiKey, request({ changes: { weights: [weightBody(id, 70.5)] } }));

    let weightRows = await rows<Record<string, unknown>>('SELECT * FROM weights');
    expect(weightRows).toHaveLength(1);
    expect(Number(weightRows[0]?.weight_kg)).toBe(70.5);
    expect(weightRows[0]?.occurred_at_ms).toBe(Date.parse('2026-10-27T07:00:00Z'));

    const second = await pushOk(
      device.apiKey,
      request({ changes: { weights: [weightBody(id, 71.2, iso(10 * 60_000))] } }),
    );
    expect(second.accepted.weights).toBe(1);
    weightRows = await rows<Record<string, unknown>>('SELECT * FROM weights');
    expect(weightRows).toHaveLength(1);
    expect(Number(weightRows[0]?.weight_kg)).toBe(71.2);
  });

  it('小记插入与更新（自然键同 id）', async () => {
    const device = await registerDevice();
    const id = crypto.randomUUID();
    await pushOk(device.apiKey, request({ changes: { journals: [journalBody(id, '第一版')] } }));

    let journalRows = await rows<Record<string, unknown>>('SELECT * FROM journals');
    expect(journalRows).toHaveLength(1);
    expect(journalRows[0]?.text).toBe('第一版');
    expect(journalRows[0]?.date_ms).toBe(Date.parse('2026-10-27T04:00:00Z'));

    const second = await pushOk(
      device.apiKey,
      request({ changes: { journals: [journalBody(id, '第二版', iso(10 * 60_000))] } }),
    );
    expect(second.accepted.journals).toBe(1);
    journalRows = await rows<Record<string, unknown>>('SELECT * FROM journals');
    expect(journalRows).toHaveLength(1);
    expect(journalRows[0]?.text).toBe('第二版');
  });

  it('建议插入与更新', async () => {
    const device = await registerDevice();
    const id = crypto.randomUUID();
    await pushOk(
      device.apiKey,
      request({ changes: { advices: [adviceBody(id, 'journal', '建议第一版')] } }),
    );

    let adviceRows = await rows<Record<string, unknown>>('SELECT * FROM advices');
    expect(adviceRows).toHaveLength(1);
    expect(adviceRows[0]?.channel).toBe('journal');
    expect(adviceRows[0]?.generated_at_ms).toBe(Date.parse('2026-10-27T05:00:00Z'));

    const second = await pushOk(
      device.apiKey,
      request({ changes: { advices: [adviceBody(id, 'journal', '建议第二版', iso(10 * 60_000))] } }),
    );
    expect(second.accepted.advices).toBe(1);
    adviceRows = await rows<Record<string, unknown>>('SELECT * FROM advices');
    expect(adviceRows).toHaveLength(1);
    expect(adviceRows[0]?.content).toBe('建议第二版');
  });

  it('健康快照存 JSON，内嵌运动落 workouts 表', async () => {
    const device = await registerDevice();
    const snapshotId = crypto.randomUUID();
    const workoutId = crypto.randomUUID();
    const body = await pushOk(
      device.apiKey,
      request({
        changes: {
          healthSnapshots: [
            snapshotBody(snapshotId, { workouts: [workoutBody(workoutId)] }),
          ],
        },
      }),
    );

    expect(body.accepted.healthSnapshots).toBe(1);
    expect(body.accepted.workouts).toBe(0);

    const snapshotRows = await rows<Record<string, unknown>>('SELECT * FROM health_snapshots');
    expect(snapshotRows).toHaveLength(1);
    expect(snapshotRows[0]?.date_ms).toBe(Date.parse('2026-10-27T00:00:00Z'));
    const healthKit = JSON.parse(String(snapshotRows[0]?.healthkit_json)) as Record<string, unknown>;
    const garmin = JSON.parse(String(snapshotRows[0]?.garmin_json)) as Record<string, unknown>;
    expect(healthKit.activeKcal).toBe(620);
    expect(healthKit.hrvSource).toBe('apple-sdnn');
    expect(garmin.hrvStatus).toBe('BALANCED');
    expect(garmin.restingHeartRate).toBe(54);

    const workoutRows = await rows<Record<string, unknown>>('SELECT * FROM workouts');
    expect(workoutRows).toHaveLength(1);
    expect(workoutRows[0]?.id).toBe(workoutId);
    expect(workoutRows[0]?.snapshot_date_ms).toBe(Date.parse('2026-10-27T00:00:00Z'));
    expect(workoutRows[0]?.uuid).toBe(workoutId);
    expect(workoutRows[0]?.activity_type).toBe('running');
  });

  it('健康快照同 id 更新 JSON 与客户端时间', async () => {
    const device = await registerDevice();
    const snapshotId = crypto.randomUUID();
    await pushOk(device.apiKey, request({ changes: { healthSnapshots: [snapshotBody(snapshotId)] } }));

    const updated = {
      ...snapshotBody(snapshotId, { clientUpdatedAt: iso(10 * 60_000) }),
      healthKit: { activeKcal: 999 },
    };
    const body = await pushOk(
      device.apiKey,
      request({ changes: { healthSnapshots: [updated] } }),
    );
    expect(body.accepted.healthSnapshots).toBe(1);

    const snapshotRows = await rows<Record<string, unknown>>('SELECT * FROM health_snapshots');
    expect(snapshotRows).toHaveLength(1);
    const healthKit = JSON.parse(String(snapshotRows[0]?.healthkit_json)) as Record<string, unknown>;
    expect(healthKit.activeKcal).toBe(999);
  });

  it('顶层 workouts 与快照内嵌同 id 不产生重复行', async () => {
    const device = await registerDevice();
    const snapshotId = crypto.randomUUID();
    const workoutId = crypto.randomUUID();
    const body = await pushOk(
      device.apiKey,
      request({
        changes: {
          healthSnapshots: [snapshotBody(snapshotId, { workouts: [workoutBody(workoutId)] })],
          workouts: [workoutBody(workoutId)],
        },
      }),
    );

    expect(body.accepted.healthSnapshots).toBe(1);
    expect(body.accepted.workouts).toBe(1);
    expect(await countRows('workouts')).toBe(1);
  });

  it('顶层 workout 再次 push 更新，snapshot_date_ms 取 startAt 自然日', async () => {
    const device = await registerDevice();
    const id = crypto.randomUUID();
    await pushOk(device.apiKey, request({ changes: { workouts: [workoutBody(id, 30)] } }));

    const second = await pushOk(
      device.apiKey,
      request({
        sentAt: '2026-10-27T12:10:00Z',
        changes: { workouts: [workoutBody(id, 45)] },
      }),
    );
    expect(second.accepted.workouts).toBe(1);

    const workoutRows = await rows<Record<string, unknown>>('SELECT * FROM workouts');
    expect(workoutRows).toHaveLength(1);
    expect(Number(workoutRows[0]?.duration_minutes)).toBe(45);
    expect(workoutRows[0]?.snapshot_date_ms).toBe(Date.parse('2026-10-27T00:00:00Z'));
  });
});

describe('自然键冲突', () => {
  it('小记同 businessDay 不同 id → conflict，不产生第二行', async () => {
    const device = await registerDevice();
    const firstId = crypto.randomUUID();
    await pushOk(device.apiKey, request({ changes: { journals: [journalBody(firstId, '原始内容')] } }));

    const body = await pushOk(
      device.apiKey,
      request({
        changes: { journals: [journalBody(crypto.randomUUID(), '竞争者', iso(10 * 60_000))] },
      }),
    );
    expect(body.accepted.journals).toBe(0);
    expect(body.conflicts).toBe(1);
    expect(body.skipped).toBe(0);
    expect(await countRows('journals')).toBe(1);

    const journalRows = await rows<Record<string, unknown>>('SELECT id, text FROM journals');
    expect(journalRows[0]?.id).toBe(firstId);
    expect(journalRows[0]?.text).toBe('原始内容');
  });

  it('建议同日同渠道一条；不同渠道两条', async () => {
    const device = await registerDevice();
    const journalAdvice = crypto.randomUUID();
    const body = await pushOk(
      device.apiKey,
      request({
        changes: {
          advices: [
            adviceBody(journalAdvice, 'journal', '小记建议'),
            adviceBody(crypto.randomUUID(), 'food', '饮食建议'),
          ],
        },
      }),
    );
    expect(body.accepted.advices).toBe(2);
    expect(await countRows('advices')).toBe(2);

    const conflict = await pushOk(
      device.apiKey,
      request({
        changes: {
          advices: [adviceBody(crypto.randomUUID(), 'journal', '冒名建议', iso(10 * 60_000))],
        },
      }),
    );
    expect(conflict.accepted.advices).toBe(0);
    expect(conflict.conflicts).toBe(1);
    expect(await countRows('advices')).toBe(2);
  });

  it('健康快照同 date 不同 id → conflict，不产生第二行', async () => {
    const device = await registerDevice();
    const firstId = crypto.randomUUID();
    await pushOk(
      device.apiKey,
      request({ changes: { healthSnapshots: [snapshotBody(firstId)] } }),
    );

    const body = await pushOk(
      device.apiKey,
      request({
        changes: {
          healthSnapshots: [
            snapshotBody(crypto.randomUUID(), { clientUpdatedAt: iso(10 * 60_000) }),
          ],
        },
      }),
    );
    expect(body.accepted.healthSnapshots).toBe(0);
    expect(body.conflicts).toBe(1);
    expect(await countRows('health_snapshots')).toBe(1);

    const snapshotRows = await rows<Record<string, unknown>>('SELECT id FROM health_snapshots');
    expect(snapshotRows[0]?.id).toBe(firstId);
  });

  it('同一批次内两个 id 抢同一 businessDay：先到者胜，后者 conflict', async () => {
    const device = await registerDevice();
    const firstId = crypto.randomUUID();
    const body = await pushOk(
      device.apiKey,
      request({
        changes: {
          journals: [
            journalBody(firstId, '先到', iso(0)),
            journalBody(crypto.randomUUID(), '后到', iso(5 * 60_000)),
          ],
        },
      }),
    );
    expect(body.accepted.journals).toBe(1);
    expect(body.conflicts).toBe(1);
    expect(await countRows('journals')).toBe(1);

    const journalRows = await rows<Record<string, unknown>>('SELECT id, text FROM journals');
    expect(journalRows[0]?.id).toBe(firstId);
    expect(journalRows[0]?.text).toBe('先到');
  });

  it('软删后同一自然键允许新 id 插入', async () => {
    const device = await registerDevice();
    const firstId = crypto.randomUUID();
    await pushOk(device.apiKey, request({ changes: { journals: [journalBody(firstId, '旧小记')] } }));
    await pushOk(device.apiKey, request({ changes: { deletions: [deletionBody('journal', firstId)] } }));

    const body = await pushOk(
      device.apiKey,
      request({
        changes: { journals: [journalBody(crypto.randomUUID(), '新小记', iso(15 * 60_000))] },
      }),
    );
    expect(body.accepted.journals).toBe(1);
    expect(body.conflicts).toBe(0);
    expect(await countRows('journals')).toBe(2);
  });
});

describe('软删除', () => {
  it('删除餐食：软删父行、清理 food_items 与 photos 行；重复删除幂等', async () => {
    const device = await registerDevice();
    const mealId = crypto.randomUUID();
    await pushOk(
      device.apiKey,
      request({ changes: { meals: [mealBody(mealId, { items: [foodItem('A'), foodItem('B')] })] } }),
    );
    // 2B1 不写照片，但删除逻辑应清理历史 photos 行（若 2B2 已写入）。
    await env.DB.prepare(
      `INSERT INTO photos (account_id, meal_id, idx, r2_key, content_type, size_bytes, sha256, created_at_ms)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
    )
      .bind(device.accountId, mealId, 0, 'photos/x.jpg', 'image/jpeg', 100, 'f'.repeat(64), Date.now())
      .run();

    const body = await pushOk(
      device.apiKey,
      request({ changes: { deletions: [deletionBody('meal', mealId)] } }),
    );
    expect(body.accepted.deletions).toBe(1);

    const mealRows = await rows<Record<string, unknown>>('SELECT * FROM meals');
    expect(mealRows).toHaveLength(1);
    expect(Number(mealRows[0]?.deleted_at_ms)).toBe(T0 + 5 * 60_000);
    expect(await countRows('food_items')).toBe(0);
    expect(await countRows('photos')).toBe(0);

    // 完全相同的删除重放：跳过，不再推进时间。
    const repeat = await pushOk(
      device.apiKey,
      request({ changes: { deletions: [deletionBody('meal', mealId)] } }),
    );
    expect(repeat.accepted.deletions).toBe(0);
    expect(repeat.skipped).toBe(1);
    expect(await countRows('meals')).toBe(1);
  });

  it('体重/小记/建议/快照/运动均可软删，重复删除幂等', async () => {
    const device = await registerDevice();
    const weightId = crypto.randomUUID();
    const journalId = crypto.randomUUID();
    const adviceId = crypto.randomUUID();
    const snapshotId = crypto.randomUUID();
    const workoutId = crypto.randomUUID();

    await pushOk(
      device.apiKey,
      request({
        changes: {
          weights: [weightBody(weightId, 70)],
          journals: [journalBody(journalId, '待删除')],
          advices: [adviceBody(adviceId, 'journal', '待删除')],
          healthSnapshots: [snapshotBody(snapshotId)],
          workouts: [workoutBody(workoutId)],
        },
      }),
    );

    const deletions = [
      deletionBody('weight', weightId),
      deletionBody('journal', journalId),
      deletionBody('advice', adviceId),
      deletionBody('healthSnapshot', snapshotId),
      deletionBody('workout', workoutId),
    ];
    const body = await pushOk(device.apiKey, request({ changes: { deletions } }));
    expect(body.accepted.deletions).toBe(5);

    for (const table of ['weights', 'journals', 'advices', 'health_snapshots', 'workouts']) {
      const tableRows = await rows<Record<string, unknown>>(`SELECT deleted_at_ms FROM ${table}`);
      expect(tableRows).toHaveLength(1);
      expect(Number(tableRows[0]?.deleted_at_ms)).toBe(T0 + 5 * 60_000);
    }

    const repeat = await pushOk(device.apiKey, request({ changes: { deletions } }));
    expect(repeat.accepted.deletions).toBe(0);
    expect(repeat.skipped).toBe(5);
  });

  it('删除时间早于客户端更新时间 → skipped，行保持未删除', async () => {
    const device = await registerDevice();
    const id = crypto.randomUUID();
    await pushOk(
      device.apiKey,
      request({ changes: { weights: [weightBody(id, 70, iso(10 * 60_000))] } }),
    );

    const body = await pushOk(
      device.apiKey,
      request({ changes: { deletions: [deletionBody('weight', id, iso(5 * 60_000))] } }),
    );
    expect(body.accepted.deletions).toBe(0);
    expect(body.skipped).toBe(1);

    const weightRows = await rows<Record<string, unknown>>('SELECT deleted_at_ms FROM weights');
    expect(weightRows[0]?.deleted_at_ms).toBeNull();
  });

  it('删除不存在的行 → skipped，不伪造墓碑', async () => {
    const device = await registerDevice();
    const body = await pushOk(
      device.apiKey,
      request({ changes: { deletions: [deletionBody('weight', crypto.randomUUID())] } }),
    );
    expect(body.accepted.deletions).toBe(0);
    expect(body.skipped).toBe(1);
    expect(await countRows('weights')).toBe(0);
  });
});

describe('LWW（clientUpdatedAt）', () => {
  it('旧值不覆盖新值，新值覆盖旧值', async () => {
    const device = await registerDevice();
    const id = crypto.randomUUID();

    await pushOk(device.apiKey, request({ changes: { weights: [weightBody(id, 70, iso(10 * 60_000))] } }));
    const older = await pushOk(
      device.apiKey,
      request({ changes: { weights: [weightBody(id, 60, iso(5 * 60_000))] } }),
    );
    expect(older.skipped).toBe(1);
    expect(older.accepted.weights).toBe(0);

    let weightRows = await rows<Record<string, unknown>>('SELECT * FROM weights');
    expect(Number(weightRows[0]?.weight_kg)).toBe(70);

    const newer = await pushOk(
      device.apiKey,
      request({ changes: { weights: [weightBody(id, 80, iso(15 * 60_000))] } }),
    );
    expect(newer.accepted.weights).toBe(1);
    weightRows = await rows<Record<string, unknown>>('SELECT * FROM weights');
    expect(Number(weightRows[0]?.weight_kg)).toBe(80);
  });

  it('同一批次内同 id 的记录按 clientUpdatedAt 取较新者', async () => {
    const device = await registerDevice();
    const id = crypto.randomUUID();
    const body = await pushOk(
      device.apiKey,
      request({
        changes: {
          weights: [weightBody(id, 80, iso(10 * 60_000)), weightBody(id, 60, iso(0))],
        },
      }),
    );
    expect(body.accepted.weights).toBe(1);
    expect(body.skipped).toBe(1);

    const weightRows = await rows<Record<string, unknown>>('SELECT weight_kg FROM weights');
    expect(weightRows).toHaveLength(1);
    expect(Number(weightRows[0]?.weight_kg)).toBe(80);
  });

  it('相等 clientUpdatedAt 视为幂等：skipped，不重复写', async () => {
    const device = await registerDevice();
    const id = crypto.randomUUID();
    const first = await pushOk(device.apiKey, request({ changes: { weights: [weightBody(id, 70)] } }));
    expect(first.accepted.weights).toBe(1);

    const second = await pushOk(device.apiKey, request({ changes: { weights: [weightBody(id, 99)] } }));
    expect(second.skipped).toBe(1);
    expect(second.accepted.weights).toBe(0);

    const weightRows = await rows<Record<string, unknown>>('SELECT * FROM weights');
    expect(Number(weightRows[0]?.weight_kg)).toBe(70);
  });

  it('旧餐食更新不覆盖新餐食的子行', async () => {
    const device = await registerDevice();
    const id = crypto.randomUUID();
    const newItem = foodItem('新菜品');
    await pushOk(
      device.apiKey,
      request({
        changes: { meals: [mealBody(id, { name: '新名字', items: [newItem], clientUpdatedAt: iso(10 * 60_000) })] },
      }),
    );

    const oldItem = foodItem('旧菜品');
    const older = await pushOk(
      device.apiKey,
      request({
        changes: { meals: [mealBody(id, { name: '旧名字', items: [oldItem], clientUpdatedAt: iso(0) })] },
      }),
    );
    expect(older.skipped).toBe(1);

    const mealRows = await rows<Record<string, unknown>>('SELECT name FROM meals');
    expect(mealRows[0]?.name).toBe('新名字');
    const itemRows = await rows<Record<string, unknown>>('SELECT id FROM food_items');
    expect(itemRows).toHaveLength(1);
    expect(itemRows[0]?.id).toBe(newItem.id);
  });
});

describe('账户隔离', () => {
  it('A 的 push 不影响 B；同 id 在不同账户各有一行', async () => {
    const a = await registerDevice('iPhone-A');
    const b = await registerDevice('iPhone-B');
    const mealId = crypto.randomUUID();

    await pushOk(a.apiKey, request({ changes: { meals: [mealBody(mealId, { name: 'A 的午餐' })] } }));
    await pushOk(b.apiKey, request({ changes: { meals: [mealBody(mealId, { name: 'B 的午餐' })] } }));

    const mealRows = await rows<Record<string, unknown>>('SELECT * FROM meals ORDER BY account_id');
    expect(mealRows).toHaveLength(2);
    expect(mealRows.map((row) => row.account_id).sort()).toEqual([a.accountId, b.accountId].sort());
    expect(mealRows.map((row) => row.name).sort()).toEqual(['A 的午餐', 'B 的午餐']);
  });

  it('不同账户可以有同一 businessDay 的小记（自然键含 account_id）', async () => {
    const a = await registerDevice('iPhone-A');
    const b = await registerDevice('iPhone-B');
    const first = await pushOk(
      a.apiKey,
      request({ changes: { journals: [journalBody(crypto.randomUUID(), 'A 的小记')] } }),
    );
    const second = await pushOk(
      b.apiKey,
      request({ changes: { journals: [journalBody(crypto.randomUUID(), 'B 的小记')] } }),
    );

    expect(first.accepted.journals).toBe(1);
    expect(second.accepted.journals).toBe(1);
    expect(second.conflicts).toBe(0);
    expect(await countRows('journals')).toBe(2);
  });

  it('body/query 里的 accountId 被忽略，只写鉴权账户', async () => {
    const a = await registerDevice('iPhone-A');
    const b = await registerDevice('iPhone-B');
    const mealId = crypto.randomUUID();

    const payload = request({
      changes: {
        meals: [
          {
            ...mealBody(mealId, { name: '注入尝试' }),
            accountId: a.accountId,
          },
        ],
      },
    });
    const response = await SELF.fetch(`${BASE_URL}/v1/sync/push?accountId=${a.accountId}`, {
      method: 'POST',
      headers: jsonHeaders(authHeaders(b.apiKey)),
      body: JSON.stringify({ ...payload, accountId: a.accountId }),
    });
    expect(response.status).toBe(200);

    const mealRows = await rows<Record<string, unknown>>('SELECT account_id, name FROM meals');
    expect(mealRows).toHaveLength(1);
    expect(mealRows[0]?.account_id).toBe(b.accountId);
    expect(mealRows[0]?.name).toBe('注入尝试');

    const aMealRows = await rows<Record<string, unknown>>('SELECT * FROM meals WHERE account_id = ?', [a.accountId]);
    expect(aMealRows).toHaveLength(0);
  });
});

describe('批次限制与校验', () => {
  it('超过 100 条 → 413', async () => {
    const device = await registerDevice();
    const weights = Array.from({ length: 101 }, () => weightBody(crypto.randomUUID(), 70));
    const response = await push(device.apiKey, request({ changes: { weights } }));
    expect(response.status).toBe(413);
    const body = await readJson<ApiErrorBody>(response);
    expect(body.code).toBe('payload_too_large');
    expect(await countRows('weights')).toBe(0);
    expect(await countRows('sync_batches')).toBe(0);
  });

  it('schemaVersion 不为 1 → 422', async () => {
    const device = await registerDevice();
    const response = await push(device.apiKey, request({ schemaVersion: 2 }));
    expect(response.status).toBe(422);
    const body = await readJson<ApiErrorBody>(response);
    expect(body.code).toBe('validation_failed');
    expect(body.message).toContain('schemaVersion');
  });

  it('非法日期 → 422，错误只含字段路径不含字段值', async () => {
    const device = await registerDevice();
    const secretText = 'private-journal-content';
    const response = await push(
      device.apiKey,
      request({
        changes: {
          journals: [
            {
              ...journalBody(crypto.randomUUID(), secretText),
              date: '2026-10-27 04:00:00',
            },
          ],
        },
      }),
    );
    expect(response.status).toBe(422);
    const raw = await response.text();
    expect(raw).toContain('changes.journals.0.date');
    expect(raw).not.toContain('2026-10-27 04:00:00');
    expect(raw).not.toContain(secretText);
    expect(raw).not.toContain(device.apiKey);
  });

  it('未知删除实体类型 → 422', async () => {
    const device = await registerDevice();
    const response = await push(
      device.apiKey,
      request({ changes: { deletions: [deletionBody('photo', crypto.randomUUID())] } }),
    );
    expect(response.status).toBe(422);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('validation_failed');
  });

  it('请求体超过 5MB → 413', async () => {
    const device = await registerDevice();
    const hugeText = 'x'.repeat(5 * 1024 * 1024 + 1024);
    const response = await push(
      device.apiKey,
      request({
        changes: {
          journals: [journalBody(crypto.randomUUID(), hugeText)],
        },
      }),
    );
    expect(response.status).toBe(413);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('payload_too_large');
    expect(await countRows('journals')).toBe(0);
  });
});

describe('businessDay 日历校验（写入侧）', () => {
  async function listedMeals(apiKey: string): Promise<{ id: string; businessDay: string }[]> {
    const response = await SELF.fetch(`${BASE_URL}/v1/meals`, { headers: authHeaders(apiKey) });
    expect(response.status).toBe(200);
    return (await readJson<{ data: { id: string; businessDay: string }[] }>(response)).data;
  }

  function mealWithDay(id: string, businessDay: string): Record<string, unknown> {
    return { ...mealBody(id), businessDay };
  }

  it('不存在的日历日 2026-02-30 → 422，且不入库', async () => {
    const device = await registerDevice();
    const mealId = crypto.randomUUID();
    const response = await push(
      device.apiKey,
      request({ changes: { meals: [mealWithDay(mealId, '2026-02-30')] } }),
    );

    expect(response.status).toBe(422);
    const raw = await response.text();
    expect((JSON.parse(raw) as ApiErrorBody).code).toBe('validation_failed');
    expect(raw).toContain('changes.meals.0.businessDay');
    // 错误只含字段路径，不回显用户输入值。
    expect(raw).not.toContain('2026-02-30');

    expect(await countRows('meals')).toBe(0);
    expect(await countRows('food_items')).toBe(0);
    expect(await countRows('sync_batches')).toBe(0);
    expect(await listedMeals(device.apiKey)).toEqual([]);
  });

  it('月份/日期越界 2026-13-45、2026-00-00 → 422', async () => {
    const device = await registerDevice();
    for (const value of ['2026-13-45', '2026-00-00']) {
      const response = await push(
        device.apiKey,
        request({ changes: { meals: [mealWithDay(crypto.randomUUID(), value)] } }),
      );
      expect(response.status, value).toBe(422);
      const body = await readJson<ApiErrorBody>(response);
      expect(body.code, value).toBe('validation_failed');
      expect(body.message, value).toContain('changes.meals.0.businessDay');
      expect(body.message, value).not.toContain(value);
    }
    expect(await countRows('meals')).toBe(0);
    expect(await countRows('sync_batches')).toBe(0);
  });

  it('闰年边界：2024-02-29 / 2000-02-29 合法，2023-02-29 / 1900-02-29 非法', async () => {
    const device = await registerDevice();

    for (const value of ['2024-02-29', '2000-02-29']) {
      const body = await pushOk(
        device.apiKey,
        request({ changes: { meals: [mealWithDay(crypto.randomUUID(), value)] } }),
      );
      expect(body.accepted.meals, value).toBe(1);
    }
    const acceptedDays = (await listedMeals(device.apiKey)).map((meal) => meal.businessDay).sort();
    expect(acceptedDays).toEqual(['2000-02-29', '2024-02-29']);

    for (const value of ['2023-02-29', '1900-02-29']) {
      const response = await push(
        device.apiKey,
        request({ changes: { meals: [mealWithDay(crypto.randomUUID(), value)] } }),
      );
      expect(response.status, value).toBe(422);
      expect((await readJson<ApiErrorBody>(response)).message, value).toContain(
        'changes.meals.0.businessDay',
      );
    }
    // 非闰年日期未入库：库里仍只有两条合法闰日。
    expect(await countRows('meals')).toBe(2);
  });

  it('合法值 2026-12-09 → 200 且可读出（不误伤）', async () => {
    const device = await registerDevice();
    const mealId = crypto.randomUUID();
    const body = await pushOk(
      device.apiKey,
      request({ changes: { meals: [mealWithDay(mealId, '2026-12-09')] } }),
    );
    expect(body.accepted.meals).toBe(1);

    const listed = await listedMeals(device.apiKey);
    expect(listed).toHaveLength(1);
    expect(listed[0]?.id).toBe(mealId);
    expect(listed[0]?.businessDay).toBe('2026-12-09');
  });

  it('同一批混入非法日期 → 整批 422，合法条也不入库', async () => {
    const device = await registerDevice();
    const response = await push(
      device.apiKey,
      request({
        changes: {
          meals: [
            mealWithDay(crypto.randomUUID(), '2026-12-09'),
            mealWithDay(crypto.randomUUID(), '2026-02-30'),
          ],
        },
      }),
    );
    expect(response.status).toBe(422);
    expect(await countRows('meals')).toBe(0);
    expect(await countRows('sync_batches')).toBe(0);
  });

  it('journals / advices 的 businessDay 同样校验', async () => {
    const device = await registerDevice();

    const journalResponse = await push(
      device.apiKey,
      request({
        changes: { journals: [journalBody(crypto.randomUUID(), '日记', iso(0), '2026-02-30')] },
      }),
    );
    expect(journalResponse.status).toBe(422);
    expect((await readJson<ApiErrorBody>(journalResponse)).message).toContain(
      'changes.journals.0.businessDay',
    );

    const adviceResponse = await push(
      device.apiKey,
      request({
        changes: {
          advices: [adviceBody(crypto.randomUUID(), 'journal', '建议', iso(0), '2026-13-45')],
        },
      }),
    );
    expect(adviceResponse.status).toBe(422);
    expect((await readJson<ApiErrorBody>(adviceResponse)).message).toContain(
      'changes.advices.0.businessDay',
    );

    expect(await countRows('journals')).toBe(0);
    expect(await countRows('advices')).toBe(0);
    expect(await countRows('sync_batches')).toBe(0);
  });
});

describe('响应计数与混合批次', () => {
  it('同一批次内 upsert 后删除：删除优先，子行清理', async () => {
    const device = await registerDevice();
    const mealId = crypto.randomUUID();
    const body = await pushOk(
      device.apiKey,
      request({
        changes: {
          meals: [mealBody(mealId, { clientUpdatedAt: iso(0) })],
          deletions: [deletionBody('meal', mealId, iso(5 * 60_000))],
        },
      }),
    );
    expect(body.accepted.meals).toBe(1);
    expect(body.accepted.deletions).toBe(1);

    const mealRows = await rows<Record<string, unknown>>('SELECT deleted_at_ms FROM meals');
    expect(mealRows).toHaveLength(1);
    expect(Number(mealRows[0]?.deleted_at_ms)).toBe(T0 + 5 * 60_000);
    expect(await countRows('food_items')).toBe(0);
  });

  it('各实体计数准确', async () => {
    const device = await registerDevice();
    const mealId = crypto.randomUUID();

    // 先写一条待删除的餐食，让 deletions 有真实目标。
    await pushOk(device.apiKey, request({ changes: { meals: [mealBody(mealId)] } }));

    const body = await pushOk(
      device.apiKey,
      request({
        changes: {
          weights: [weightBody(crypto.randomUUID(), 70)],
          journals: [journalBody(crypto.randomUUID(), '今天不错')],
          advices: [adviceBody(crypto.randomUUID(), 'journal', '继续保持')],
          healthSnapshots: [snapshotBody(crypto.randomUUID())],
          workouts: [workoutBody(crypto.randomUUID())],
          deletions: [deletionBody('meal', mealId)],
        },
      }),
    );

    expect(body.accepted).toEqual({
      meals: 0,
      weights: 1,
      journals: 1,
      advices: 1,
      healthSnapshots: 1,
      workouts: 1,
      deletions: 1,
    });
    expect(body.skipped).toBe(0);
    expect(body.conflicts).toBe(0);

    expect(await countRows('meals')).toBe(1);
    expect(await countRows('weights')).toBe(1);
    expect(await countRows('journals')).toBe(1);
    expect(await countRows('advices')).toBe(1);
    expect(await countRows('health_snapshots')).toBe(1);
    expect(await countRows('workouts')).toBe(1);
  });
});
