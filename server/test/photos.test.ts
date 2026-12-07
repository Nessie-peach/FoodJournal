/**
 * Sprint 2B2A：餐食照片 `PUT/GET/DELETE /v1/meals/{id}/photos/{index}`。
 *
 * 覆盖：鉴权/scope（设备可写、client 只读 read:photos）、index/content-type/大小/摘要校验、
 *       账户隔离、幂等上传、同 index 替换清理旧 R2、删除清理 R2、幂等删除、
 *       push 时 manifest 少图清理，以及错误体不回显 key/照片内容。
 * 断言直接读 Miniflare 的 D1 与 R2；不打印/断言完整 key。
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

const T0 = Date.parse('2026-10-27T12:00:00Z');
const SENT_AT = '2026-10-27T12:00:01Z';
const MAX_PHOTO_BYTES = 5 * 1024 * 1024;

function iso(offsetMs: number): string {
  return new Date(T0 + offsetMs).toISOString();
}

/* ------------------------------------------------------------------ *
 * 字节夹具（只保证内容稳定与大小，服务端按 Content-Type 判定类型）
 * ------------------------------------------------------------------ */

function jpegBytes(payload = 'jpeg-payload-0'): Uint8Array {
  return new Uint8Array([0xff, 0xd8, 0xff, 0xe0, ...new TextEncoder().encode(payload), 0xff, 0xd9]);
}

function pngBytes(payload = 'png-payload-0'): Uint8Array {
  return new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, ...new TextEncoder().encode(payload)]);
}

/** 独立实现（不复用 src），用于断言服务端摘要与 key 命名。 */
async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', bytes);
  return [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, '0')).join('');
}

function expectedKey(accountId: string, mealId: string, index: number, sha256: string, ext: string): string {
  return `${accountId}/meals/${mealId}/${index}/${sha256}.${ext}`;
}

/* ------------------------------------------------------------------ *
 * HTTP 夹具
 * ------------------------------------------------------------------ */

interface PhotoResponse {
  mealId: string;
  index: number;
  contentType: string;
  sizeBytes: number;
  sha256: string;
}

function manifest(indexes: number[], sizeBytes = 128, sha256 = ''): Record<string, unknown>[] {
  return indexes.map((index) => ({ index, contentType: 'image/jpeg', sizeBytes, sha256 }));
}

function mealBody(
  mealId: string,
  options: { photos?: Record<string, unknown>[]; clientUpdatedAt?: string; name?: string } = {},
): Record<string, unknown> {
  return {
    id: mealId,
    occurredAt: '2026-10-27T10:30:00Z',
    businessDay: '2026-10-27',
    mealType: 'lunch',
    name: options.name ?? '牛肉面',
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
    photos: options.photos ?? [],
    clientUpdatedAt: options.clientUpdatedAt ?? iso(0),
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

async function createMeal(
  apiKey: string,
  mealId: string,
  options: { photos?: Record<string, unknown>[]; clientUpdatedAt?: string } = {},
): Promise<string> {
  await pushOk(apiKey, { meals: [mealBody(mealId, options)] });
  return mealId;
}

function putPhoto(
  apiKey: string,
  mealId: string,
  index: number | string,
  bytes: Uint8Array,
  contentType = 'image/jpeg',
  extra: Record<string, string> = {},
): Promise<Response> {
  return SELF.fetch(`${BASE_URL}/v1/meals/${mealId}/photos/${index}`, {
    method: 'PUT',
    headers: { ...authHeaders(apiKey), 'Content-Type': contentType, ...extra },
    body: bytes,
  });
}

function getPhoto(apiKey: string, mealId: string, index: number | string): Promise<Response> {
  return SELF.fetch(`${BASE_URL}/v1/meals/${mealId}/photos/${index}`, { headers: authHeaders(apiKey) });
}

function deletePhoto(apiKey: string, mealId: string, index: number | string): Promise<Response> {
  return SELF.fetch(`${BASE_URL}/v1/meals/${mealId}/photos/${index}`, {
    method: 'DELETE',
    headers: authHeaders(apiKey),
  });
}

async function putOk(
  apiKey: string,
  mealId: string,
  index: number,
  bytes: Uint8Array,
  contentType = 'image/jpeg',
): Promise<PhotoResponse> {
  const response = await putPhoto(apiKey, mealId, index, bytes, contentType);
  if (response.status !== 200) {
    throw new Error(`put failed: ${response.status} ${await response.text()}`);
  }
  return readJson<PhotoResponse>(response);
}

/* ------------------------------------------------------------------ *
 * D1 / R2 断言夹具
 * ------------------------------------------------------------------ */

interface PhotoRowShape {
  idx: number;
  r2_key: string;
  content_type: string;
  size_bytes: number;
  sha256: string;
  created_at_ms: number;
}

async function rows<T>(sql: string, params: readonly (string | number)[] = []): Promise<T[]> {
  const { results } = await env.DB.prepare(sql).bind(...params).all<T>();
  return results ?? [];
}

async function photoRows(accountId: string, mealId: string): Promise<PhotoRowShape[]> {
  return rows<PhotoRowShape>(
    'SELECT idx, r2_key, content_type, size_bytes, sha256, created_at_ms FROM photos WHERE account_id = ? AND meal_id = ? ORDER BY idx',
    [accountId, mealId],
  );
}

async function r2Has(key: string): Promise<boolean> {
  return (await env.PHOTOS.get(key)) !== null;
}

/* ------------------------------------------------------------------ *
 * 1. 鉴权与 scope
 * ------------------------------------------------------------------ */

describe('照片：鉴权与 scope', () => {
  it('无 key → PUT/GET/DELETE 都是 401', async () => {
    const { accountId, apiKey } = await registerDevice('iPhone-A');
    const mealId = await createMeal(apiKey, crypto.randomUUID());
    const url = `${BASE_URL}/v1/meals/${mealId}/photos/0`;

    const put = await SELF.fetch(url, { method: 'PUT', headers: { 'Content-Type': 'image/jpeg' }, body: jpegBytes() });
    const get = await SELF.fetch(url);
    const del = await SELF.fetch(url, { method: 'DELETE' });

    expect(put.status).toBe(401);
    expect(get.status).toBe(401);
    expect(del.status).toBe(401);
    expect(accountId).toBeTruthy();
  });

  it('client key 不能 PUT / DELETE → 403', async () => {
    const device = await registerDevice('iPhone-A');
    const client = await createClient(device.apiKey, { name: 'mac', scopes: ['read:photos'] });
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());

    const put = await putPhoto(client.apiKey, mealId, 0, jpegBytes());
    const del = await deletePhoto(client.apiKey, mealId, 0);

    expect(put.status).toBe(403);
    expect(del.status).toBe(403);
    expect((await readJson<ApiErrorBody>(put)).code).toBe('forbidden');
  });

  it('设备 key 缺 sync:write → PUT/DELETE 403', async () => {
    const limitedKey = 'fjdev_limited_write_scope_placeholder';
    const { accountId } = await insertDeviceWithScopes({ apiKey: limitedKey, scopes: ['read:self'] });
    const mealId = crypto.randomUUID();
    await env.DB.prepare(
      `INSERT INTO meals (account_id, id, occurred_at_ms, business_day, meal_type, name,
         client_updated_at_ms, server_updated_at_ms, deleted_at_ms)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL)`,
    )
      .bind(accountId, mealId, T0, '2026-10-27', 'lunch', '牛肉面', T0, T0)
      .run();

    const put = await putPhoto(limitedKey, mealId, 0, jpegBytes());
    const del = await deletePhoto(limitedKey, mealId, 0);

    expect(put.status).toBe(403);
    expect(del.status).toBe(403);
  });

  it('client key 缺 read:photos → GET 403；有 read:photos → 200', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    const payload = jpegBytes();
    await putOk(device.apiKey, mealId, 0, payload);

    const readMealsClient = await createClient(device.apiKey, { name: 'meals-only', scopes: ['read:meals'] });
    const photoClient = await createClient(device.apiKey, { name: 'photos', scopes: ['read:photos'] });

    const forbidden = await getPhoto(readMealsClient.apiKey, mealId, 0);
    expect(forbidden.status).toBe(403);
    expect((await readJson<ApiErrorBody>(forbidden)).code).toBe('forbidden');

    const ok = await getPhoto(photoClient.apiKey, mealId, 0);
    expect(ok.status).toBe(200);
    expect(new Uint8Array(await ok.arrayBuffer())).toEqual(payload);
  });

  it('设备 key 没有 read:self / read:photos → GET 403', async () => {
    const noReadKey = 'fjdev_no_read_scope_placeholder';
    const { accountId } = await insertDeviceWithScopes({ apiKey: noReadKey, scopes: ['sync:write'] });
    const mealId = crypto.randomUUID();
    await env.DB.batch([
      env.DB.prepare(
        `INSERT INTO meals (account_id, id, occurred_at_ms, business_day, meal_type, name,
           client_updated_at_ms, server_updated_at_ms, deleted_at_ms)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL)`,
      ).bind(accountId, mealId, T0, '2026-10-27', 'lunch', '牛肉面', T0, T0),
      env.DB.prepare(
        `INSERT INTO photos (account_id, meal_id, idx, r2_key, content_type, size_bytes, sha256, created_at_ms)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
      ).bind(accountId, mealId, 0, `${accountId}/meals/${mealId}/0/deadbeef.jpg`, 'image/jpeg', 10, 'deadbeef', T0),
    ]);

    expect((await getPhoto(noReadKey, mealId, 0)).status).toBe(403);
  });
});

/* ------------------------------------------------------------------ *
 * 2. 上传与校验
 * ------------------------------------------------------------------ */

describe('照片：上传与校验', () => {
  it('PUT JPEG → 200，D1 行与 R2 对象就位', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    const bytes = jpegBytes('lunch-photo');
    const sha = await sha256Hex(bytes);

    const body = await putOk(device.apiKey, mealId, 0, bytes);

    expect(body).toEqual({
      mealId,
      index: 0,
      contentType: 'image/jpeg',
      sizeBytes: bytes.byteLength,
      sha256: sha,
    });

    const [row] = await photoRows(device.accountId, mealId);
    expect(row).toBeDefined();
    expect(row?.idx).toBe(0);
    expect(row?.content_type).toBe('image/jpeg');
    expect(row?.size_bytes).toBe(bytes.byteLength);
    expect(row?.sha256).toBe(sha);
    expect(row?.r2_key).toBe(expectedKey(device.accountId, mealId, 0, sha, 'jpg'));

    const object = await env.PHOTOS.get(row?.r2_key ?? '');
    expect(object).not.toBeNull();
    expect(new Uint8Array(await (object as R2ObjectBody).arrayBuffer())).toEqual(bytes);
    expect(object?.httpMetadata?.contentType).toBe('image/jpeg');
  });

  it('重复 PUT 相同内容 → 幂等 200，不重写 R2 行', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    const bytes = jpegBytes('same-bytes');

    await putOk(device.apiKey, mealId, 0, bytes);
    const [before] = await photoRows(device.accountId, mealId);

    await new Promise((resolve) => setTimeout(resolve, 5));
    const second = await putOk(device.apiKey, mealId, 0, bytes);

    const all = await photoRows(device.accountId, mealId);
    expect(all).toHaveLength(1);
    expect(second.sha256).toBe(before?.sha256);
    expect(all[0]?.created_at_ms).toBe(before?.created_at_ms);
    expect(all[0]?.r2_key).toBe(before?.r2_key);
  });

  it('PUT PNG → content-type 与扩展名正确', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    const bytes = pngBytes('png-photo');
    const sha = await sha256Hex(bytes);

    const body = await putOk(device.apiKey, mealId, 1, bytes, 'image/png');

    expect(body.contentType).toBe('image/png');
    const [row] = await photoRows(device.accountId, mealId);
    expect(row?.r2_key).toBe(expectedKey(device.accountId, mealId, 1, sha, 'png'));
    expect(await r2Has(row?.r2_key ?? '')).toBe(true);
  });

  it('Content-Type 不是 JPEG/PNG → 415', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());

    for (const contentType of ['text/plain', 'image/gif', 'application/octet-stream']) {
      const response = await putPhoto(device.apiKey, mealId, 0, jpegBytes(), contentType);
      expect(response.status).toBe(415);
      expect((await readJson<ApiErrorBody>(response)).code).toBe('unsupported_media_type');
    }
    expect(await photoRows(device.accountId, mealId)).toHaveLength(0);
  });

  it('带参数/大写的 image/jpeg 仍然接受', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    const body = await putOk(device.apiKey, mealId, 0, jpegBytes(), 'IMAGE/JPEG; charset=binary');
    expect(body.contentType).toBe('image/jpeg');
  });

  it('空 body → 422', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());

    const response = await putPhoto(device.apiKey, mealId, 0, new Uint8Array());
    expect(response.status).toBe(422);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('validation_failed');
  });

  it('超过 5MB → 413，且不写行/对象', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());

    const response = await putPhoto(device.apiKey, mealId, 0, new Uint8Array(MAX_PHOTO_BYTES + 1));
    expect(response.status).toBe(413);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('payload_too_large');
    expect(await photoRows(device.accountId, mealId)).toHaveLength(0);
  });

  it('恰好 5MB 可以上传（边界内）', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    const bytes = new Uint8Array(MAX_PHOTO_BYTES);
    bytes.set([0xff, 0xd8, 0xff, 0xe0], 0);

    const body = await putOk(device.apiKey, mealId, 0, bytes);
    expect(body.sizeBytes).toBe(MAX_PHOTO_BYTES);
  });

  it('index 非法（>4 / 小数 / 非数字 / 负数）→ 422', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());

    for (const index of [5, 99, '1.5', 'abc', -1]) {
      const response = await putPhoto(device.apiKey, mealId, index, jpegBytes());
      expect(response.status).toBe(422);
      expect((await readJson<ApiErrorBody>(response)).code).toBe('validation_failed');
    }
    expect(await photoRows(device.accountId, mealId)).toHaveLength(0);
  });

  it('X-Content-SHA256 不匹配 → 422；匹配 → 200', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    const bytes = jpegBytes('sha-check');
    const sha = await sha256Hex(bytes);

    const mismatch = await putPhoto(device.apiKey, mealId, 0, bytes, 'image/jpeg', {
      'X-Content-SHA256': 'a'.repeat(64),
    });
    expect(mismatch.status).toBe(422);
    expect(await photoRows(device.accountId, mealId)).toHaveLength(0);

    const malformed = await putPhoto(device.apiKey, mealId, 0, bytes, 'image/jpeg', {
      'X-Content-SHA256': 'not-a-sha',
    });
    expect(malformed.status).toBe(422);

    const matched = await putPhoto(device.apiKey, mealId, 0, bytes, 'image/jpeg', {
      'X-Content-SHA256': sha.toUpperCase(),
    });
    expect(matched.status).toBe(200);
    expect(await photoRows(device.accountId, mealId)).toHaveLength(1);
  });

  it('不存在的餐食 / 已软删的餐食 → 404', async () => {
    const device = await registerDevice('iPhone-A');

    expect((await putPhoto(device.apiKey, crypto.randomUUID(), 0, jpegBytes())).status).toBe(404);

    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    await pushOk(device.apiKey, {
      deletions: [{ entityType: 'meal', id: mealId, clientUpdatedAt: iso(60_000) }],
    });

    expect((await putPhoto(device.apiKey, mealId, 0, jpegBytes())).status).toBe(404);
  });

  it('往别人的餐食 PUT → 404（不泄露存在性）', async () => {
    const a = await registerDevice('iPhone-A');
    const b = await registerDevice('iPhone-B');
    const mealId = await createMeal(a.apiKey, crypto.randomUUID());

    const response = await putPhoto(b.apiKey, mealId, 0, jpegBytes());
    expect(response.status).toBe(404);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('not_found');
    expect(await photoRows(a.accountId, mealId)).toHaveLength(0);
  });
});

/* ------------------------------------------------------------------ *
 * 3. 读取
 * ------------------------------------------------------------------ */

describe('照片：读取', () => {
  it('GET 返回原始字节与缓存/摘要响应头', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    const bytes = pngBytes('read-me');
    const sha = await sha256Hex(bytes);
    await putOk(device.apiKey, mealId, 2, bytes, 'image/png');

    const response = await getPhoto(device.apiKey, mealId, 2);
    expect(response.status).toBe(200);
    expect(response.headers.get('Content-Type')).toBe('image/png');
    expect(response.headers.get('ETag')).toBe(`"${sha}"`);
    expect(response.headers.get('Cache-Control')).toBe('private, max-age=3600');
    expect(response.headers.get('Content-Disposition')).toBe('inline');
    expect(new Uint8Array(await response.arrayBuffer())).toEqual(bytes);
  });

  it('照片不存在 / 餐食不存在 → 404', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());

    expect((await getPhoto(device.apiKey, mealId, 0)).status).toBe(404);
    expect((await getPhoto(device.apiKey, crypto.randomUUID(), 0)).status).toBe(404);
  });

  it('跨账户读别人的餐食/照片 → 404', async () => {
    const a = await registerDevice('iPhone-A');
    const b = await registerDevice('iPhone-B');
    const mealId = await createMeal(a.apiKey, crypto.randomUUID());
    await putOk(a.apiKey, mealId, 0, jpegBytes());

    const response = await getPhoto(b.apiKey, mealId, 0);
    expect(response.status).toBe(404);
    expect((await readJson<ApiErrorBody>(response)).code).toBe('not_found');
  });

  it('D1 行存在但 R2 对象缺失 → 404（不泄露 key）', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    await putOk(device.apiKey, mealId, 0, jpegBytes());

    const [row] = await photoRows(device.accountId, mealId);
    await env.PHOTOS.delete(row?.r2_key ?? '');

    const response = await getPhoto(device.apiKey, mealId, 0);
    expect(response.status).toBe(404);
    const text = await response.text();
    expect(text).not.toContain(device.accountId);
    expect(text).not.toContain(mealId);
  });

  it('两个账户同 index 的照片互不影响', async () => {
    const a = await registerDevice('iPhone-A');
    const b = await registerDevice('iPhone-B');
    const mealA = await createMeal(a.apiKey, crypto.randomUUID());
    const mealB = await createMeal(b.apiKey, crypto.randomUUID());
    const bytesA = jpegBytes('account-a');
    const bytesB = jpegBytes('account-b');

    await putOk(a.apiKey, mealA, 0, bytesA);
    await putOk(b.apiKey, mealB, 0, bytesB);

    expect(new Uint8Array(await (await getPhoto(a.apiKey, mealA, 0)).arrayBuffer())).toEqual(bytesA);
    expect(new Uint8Array(await (await getPhoto(b.apiKey, mealB, 0)).arrayBuffer())).toEqual(bytesB);
    expect(await photoRows(a.accountId, mealB)).toHaveLength(0);
    expect(await photoRows(b.accountId, mealA)).toHaveLength(0);
  });
});

/* ------------------------------------------------------------------ *
 * 4. 替换与删除
 * ------------------------------------------------------------------ */

describe('照片：替换与删除', () => {
  it('同 index 替换：旧 R2 对象被删除，D1 指向新摘要', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    const first = jpegBytes('first-version');
    const second = pngBytes('second-version');

    const firstBody = await putOk(device.apiKey, mealId, 0, first);
    const [beforeRow] = await photoRows(device.accountId, mealId);

    const secondBody = await putOk(device.apiKey, mealId, 0, second, 'image/png');
    expect(secondBody.sha256).not.toBe(firstBody.sha256);

    const all = await photoRows(device.accountId, mealId);
    expect(all).toHaveLength(1);
    expect(all[0]?.sha256).toBe(secondBody.sha256);
    expect(all[0]?.content_type).toBe('image/png');
    expect(all[0]?.r2_key).toBe(expectedKey(device.accountId, mealId, 0, secondBody.sha256, 'png'));

    expect(await r2Has(beforeRow?.r2_key ?? '')).toBe(false);
    expect(await r2Has(all[0]?.r2_key ?? '')).toBe(true);

    const fetched = await getPhoto(device.apiKey, mealId, 0);
    expect(new Uint8Array(await fetched.arrayBuffer())).toEqual(second);
  });

  it('DELETE → 204，D1 行与 R2 对象都删除；重复删除幂等', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    await putOk(device.apiKey, mealId, 0, jpegBytes());
    const [row] = await photoRows(device.accountId, mealId);

    const first = await deletePhoto(device.apiKey, mealId, 0);
    expect(first.status).toBe(204);
    expect(await photoRows(device.accountId, mealId)).toHaveLength(0);
    expect(await r2Has(row?.r2_key ?? '')).toBe(false);
    expect((await getPhoto(device.apiKey, mealId, 0)).status).toBe(404);

    const second = await deletePhoto(device.apiKey, mealId, 0);
    expect(second.status).toBe(204);
  });

  it('DELETE 其他 index 的照片不影响目标 index', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    await putOk(device.apiKey, mealId, 0, jpegBytes('keep-me'));
    await putOk(device.apiKey, mealId, 1, jpegBytes('delete-me'));

    expect((await deletePhoto(device.apiKey, mealId, 1)).status).toBe(204);

    const remaining = await photoRows(device.accountId, mealId);
    expect(remaining.map((row) => row.idx)).toEqual([0]);
    expect((await getPhoto(device.apiKey, mealId, 0)).status).toBe(200);
  });

  it('跨账户 DELETE → 404；餐食不存在 → 404', async () => {
    const a = await registerDevice('iPhone-A');
    const b = await registerDevice('iPhone-B');
    const mealId = await createMeal(a.apiKey, crypto.randomUUID());
    await putOk(a.apiKey, mealId, 0, jpegBytes());

    expect((await deletePhoto(b.apiKey, mealId, 0)).status).toBe(404);
    expect(await photoRows(a.accountId, mealId)).toHaveLength(1);

    expect((await deletePhoto(a.apiKey, crypto.randomUUID(), 0)).status).toBe(404);
  });
});

/* ------------------------------------------------------------------ *
 * 5. push manifest 少图清理（Sprint 2B2A 的 §3.4）
 * ------------------------------------------------------------------ */

describe('照片：push manifest 清理', () => {
  it('manifest 少图后旧 index 的 D1 行与 R2 对象被清理', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    for (const index of [0, 1, 2]) {
      await putOk(device.apiKey, mealId, index, jpegBytes(`photo-${index}`));
    }
    const before = await photoRows(device.accountId, mealId);
    expect(before.map((row) => row.idx)).toEqual([0, 1, 2]);

    // 客户端把 3 张改成 1 张：manifest 只剩 index 0，且带更新的 clientUpdatedAt。
    await pushOk(device.apiKey, {
      meals: [mealBody(mealId, { photos: manifest([0]), clientUpdatedAt: iso(60_000) })],
    });

    const after = await photoRows(device.accountId, mealId);
    expect(after.map((row) => row.idx)).toEqual([0]);

    const dropped = before.filter((row) => row.idx !== 0).map((row) => row.r2_key);
    for (const key of dropped) {
      expect(await r2Has(key)).toBe(false);
    }
    expect(await r2Has(after[0]?.r2_key ?? '')).toBe(true);
  });

  it('manifest 内的旧照片保留（客户端随后 PUT 覆盖）', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    await putOk(device.apiKey, mealId, 0, jpegBytes('keep'));
    const [before] = await photoRows(device.accountId, mealId);

    await pushOk(device.apiKey, {
      meals: [mealBody(mealId, { photos: manifest([0]), clientUpdatedAt: iso(60_000) })],
    });

    const after = await photoRows(device.accountId, mealId);
    expect(after.map((row) => row.r2_key)).toEqual([before?.r2_key]);
    expect(await r2Has(before?.r2_key ?? '')).toBe(true);
  });

  it('空 manifest → 该餐食的照片全部清理', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    await putOk(device.apiKey, mealId, 0, jpegBytes('a'));
    await putOk(device.apiKey, mealId, 1, jpegBytes('b'));
    const before = await photoRows(device.accountId, mealId);

    await pushOk(device.apiKey, { meals: [mealBody(mealId, { photos: [], clientUpdatedAt: iso(60_000) })] });

    expect(await photoRows(device.accountId, mealId)).toHaveLength(0);
    for (const row of before) {
      expect(await r2Has(row.r2_key)).toBe(false);
    }
  });

  it('软删餐食时清理它的照片 R2 对象', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    await putOk(device.apiKey, mealId, 0, jpegBytes('gone'));
    const [row] = await photoRows(device.accountId, mealId);

    await pushOk(device.apiKey, {
      deletions: [{ entityType: 'meal', id: mealId, clientUpdatedAt: iso(60_000) }],
    });

    expect(await photoRows(device.accountId, mealId)).toHaveLength(0);
    expect(await r2Has(row?.r2_key ?? '')).toBe(false);
  });

  it('LWW 更旧的 push 不会清理 manifest 之外的照片', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID(), { clientUpdatedAt: iso(60_000) });
    await putOk(device.apiKey, mealId, 0, jpegBytes('a'));
    await putOk(device.apiKey, mealId, 1, jpegBytes('b'));

    // 更旧的批次（manifest 为空）应被 LWW 跳过，照片不动。
    await pushOk(device.apiKey, { meals: [mealBody(mealId, { photos: [], clientUpdatedAt: iso(0) })] });

    expect((await photoRows(device.accountId, mealId)).map((row) => row.idx)).toEqual([0, 1]);
  });
});

/* ------------------------------------------------------------------ *
 * 6. 不泄漏
 * ------------------------------------------------------------------ */

describe('照片：错误体不泄漏', () => {
  it('错误响应不含 key/摘要/账户 id/照片字节', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());
    const bytes = jpegBytes('secret-photo-bytes');
    await putOk(device.apiKey, mealId, 0, bytes);
    const [row] = await photoRows(device.accountId, mealId);

    const wrongType = await putPhoto(device.apiKey, mealId, 0, bytes, 'text/plain');
    const badIndex = await putPhoto(device.apiKey, mealId, 9, bytes);
    const missing = await getPhoto(device.apiKey, mealId, 4);

    for (const response of [wrongType, badIndex, missing]) {
      const text = await response.text();
      expect(text).not.toContain(device.apiKey);
      expect(text).not.toContain(device.accountId);
      expect(text).not.toContain(row?.r2_key ?? row?.sha256 ?? '');
      expect(text).not.toContain(mealId);
      expect(text).not.toContain('secret-photo-bytes');
    }
  });

  it('上传响应不带照片内容，也没有公开 URL', async () => {
    const device = await registerDevice('iPhone-A');
    const mealId = await createMeal(device.apiKey, crypto.randomUUID());

    const response = await putPhoto(device.apiKey, mealId, 0, jpegBytes('no-echo'));
    const text = await response.text();
    expect(response.status).toBe(200);
    expect(text).not.toContain('http');
    expect(text).not.toContain(device.accountId);
    expect(JSON.parse(text)).toMatchObject({ mealId, index: 0, contentType: 'image/jpeg' });
  });
});
