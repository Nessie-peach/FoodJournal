/**
 * 餐食照片二进制（Sprint 2B2A）：`/v1/meals/{id}/photos/{index}`。
 *
 * - `PUT` / `DELETE`：设备 key + `sync:write`；client key 一律 403。
 * - `GET`：设备 key（`read:self` 或 `read:photos`）或只读 client key（必须 `read:photos`）。
 * - R2 为私有桶：响应不带任何 URL，错误体也不回显 key/照片内容。
 * - 账户隔离：餐食与照片查询都带鉴权上下文里的 account_id；跨账户/已软删一律 404。
 */
import { Hono, type MiddlewareHandler } from 'hono';
import { requireAuth, requireDevice, requireScope } from '../auth';
import { getLiveMealId, getPhotoRow } from '../db';
import type { AppEnv } from '../env';
import { APIError } from '../errors';
import {
  DEFAULT_MAX_PHOTO_BYTES,
  PHOTO_MAX_INDEX,
  normalizePhotoContentType,
  readPhotoBytes,
  removePhoto,
  savePhoto,
  sha256Hex,
} from '../photos/store';

export const photoRoutes = new Hono<AppEnv>();

const SHA256_HEX = /^[0-9a-f]{64}$/;

function positiveInt(raw: string | undefined, fallback: number): number {
  const value = Number(raw);
  return Number.isSafeInteger(value) && value > 0 ? value : fallback;
}

/** 路径参数 index 必须是 0–4 的十进制整数；其他一律 422（不是 404，便于客户端区分）。 */
function parsePhotoIndex(raw: string | undefined): number {
  if (!raw || !/^\d{1,2}$/.test(raw)) {
    throw APIError.validationFailed(`index must be an integer between 0 and ${PHOTO_MAX_INDEX}`);
  }
  const value = Number(raw);
  if (!Number.isSafeInteger(value) || value > PHOTO_MAX_INDEX) {
    throw APIError.validationFailed(`index must be an integer between 0 and ${PHOTO_MAX_INDEX}`);
  }
  return value;
}

/** 读照片：设备 key 有 `read:self` 或 `read:photos`；client key 必须显式带 `read:photos`。 */
const requirePhotoRead: MiddlewareHandler<AppEnv> = async (c, next) => {
  const principal = c.get('principal');
  if (!principal) throw APIError.unauthorized();
  const allowed =
    principal.type === 'device'
      ? principal.scopes.includes('read:self') || principal.scopes.includes('read:photos')
      : principal.scopes.includes('read:photos');
  if (!allowed) throw APIError.forbidden('missing required scope: read:photos');
  await next();
};

photoRoutes.put('/meals/:id/photos/:index', requireAuth, requireDevice, requireScope('sync:write'), async (c) => {
  const principal = c.get('principal');
  const mealId = c.req.param('id');
  const index = parsePhotoIndex(c.req.param('index'));
  const maxBytes = positiveInt(c.env.MAX_PHOTO_BYTES, DEFAULT_MAX_PHOTO_BYTES);

  const contentType = normalizePhotoContentType(c.req.header('Content-Type'));
  if (!contentType) {
    throw APIError.unsupportedMediaType('Content-Type must be image/jpeg or image/png');
  }

  const declared = Number(c.req.header('Content-Length') ?? '');
  if (Number.isFinite(declared) && declared > maxBytes) {
    throw APIError.payloadTooLarge(`photo exceeds ${maxBytes} bytes`);
  }

  // 先确认餐食存在（账户归属 + 未软删），避免为 404 读取大 body。
  if (!(await getLiveMealId(c.env.DB, principal.accountId, mealId))) {
    throw APIError.notFound('meal not found');
  }

  let buffer: ArrayBuffer;
  try {
    buffer = await c.req.arrayBuffer();
  } catch {
    throw APIError.badRequest('photo body could not be read');
  }
  const bytes = new Uint8Array(buffer);
  if (bytes.byteLength === 0) throw APIError.validationFailed('photo body must not be empty');
  if (bytes.byteLength > maxBytes) throw APIError.payloadTooLarge(`photo exceeds ${maxBytes} bytes`);

  const sha256 = await sha256Hex(bytes);
  const declaredSha = c.req.header('X-Content-SHA256')?.trim().toLowerCase();
  if (declaredSha) {
    if (!SHA256_HEX.test(declaredSha)) {
      throw APIError.validationFailed('X-Content-SHA256 must be 64 lowercase hex characters');
    }
    if (declaredSha !== sha256) {
      throw APIError.validationFailed('X-Content-SHA256 does not match the uploaded bytes');
    }
  }

  const result = await savePhoto(c.env.DB, c.env.PHOTOS, {
    accountId: principal.accountId,
    mealId,
    index,
    contentType,
    bytes,
    sha256,
    nowMs: Date.now(),
  });

  c.header('Cache-Control', 'no-store');
  return c.json(
    {
      mealId,
      index,
      contentType: result.row.content_type,
      sizeBytes: result.row.size_bytes,
      sha256: result.row.sha256,
    },
    200,
  );
});

photoRoutes.get('/meals/:id/photos/:index', requireAuth, requirePhotoRead, async (c) => {
  const principal = c.get('principal');
  const mealId = c.req.param('id');
  const index = parsePhotoIndex(c.req.param('index'));

  if (!(await getLiveMealId(c.env.DB, principal.accountId, mealId))) {
    throw APIError.notFound('meal not found');
  }
  const row = await getPhotoRow(c.env.DB, principal.accountId, mealId, index);
  if (!row) throw APIError.notFound('photo not found');

  const bytes = await readPhotoBytes(c.env.PHOTOS, row);
  if (!bytes) {
    // D1 有行但 R2 缺对象：数据不一致，只记事件不泄露 key。
    console.warn(
      JSON.stringify({
        level: 'warn',
        requestId: c.get('requestId'),
        event: 'photo_object_missing',
      }),
    );
    throw APIError.notFound('photo not found');
  }

  c.header('Content-Type', row.content_type);
  c.header('ETag', `"${row.sha256}"`);
  c.header('Cache-Control', 'private, max-age=3600');
  c.header('Content-Disposition', 'inline');
  return c.body(bytes, 200);
});

photoRoutes.delete('/meals/:id/photos/:index', requireAuth, requireDevice, requireScope('sync:write'), async (c) => {
  const principal = c.get('principal');
  const mealId = c.req.param('id');
  const index = parsePhotoIndex(c.req.param('index'));

  if (!(await getLiveMealId(c.env.DB, principal.accountId, mealId))) {
    throw APIError.notFound('meal not found');
  }

  // 照片本来就没了 → 仍然 204（删除幂等），不泄露 D1 行是否存在。
  await removePhoto(c.env.DB, c.env.PHOTOS, principal.accountId, mealId, index);

  c.header('Cache-Control', 'no-store');
  return c.body(null, 204);
});
