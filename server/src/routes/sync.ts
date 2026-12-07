/**
 * `POST /v1/sync/push`：App 元数据上传（Sprint 2B1）。
 *
 * - 设备 key + `sync:write`；client key 一律 403。
 * - `account_id` 只来自鉴权上下文（body/query 注入被忽略）。
 * - `schemaVersion` 必须为 1；批次 ≤ `MAX_BATCH_RECORDS` 条、≤ `MAX_PAYLOAD_BYTES` 字节。
 */
import { Hono } from 'hono';
import { requireAuth, requireDevice, requireScope } from '../auth';
import type { AppEnv } from '../env';
import { APIError } from '../errors';
import { countSyncChanges, SYNC_SCHEMA_VERSION, syncPushSchema } from '../sync/schema';
import { pushSyncChanges } from '../sync/store';
import { parseJsonBodyLimited } from '../validation';

export const syncRoutes = new Hono<AppEnv>();

const DEFAULT_MAX_BATCH_RECORDS = 100;
const DEFAULT_MAX_PAYLOAD_BYTES = 5 * 1024 * 1024;

function positiveInt(raw: string | undefined, fallback: number): number {
  const value = Number(raw);
  return Number.isSafeInteger(value) && value > 0 ? value : fallback;
}

syncRoutes.post('/sync/push', requireAuth, requireDevice, requireScope('sync:write'), async (c) => {
  const principal = c.get('principal');
  const maxBytes = positiveInt(c.env.MAX_PAYLOAD_BYTES, DEFAULT_MAX_PAYLOAD_BYTES);
  const body = await parseJsonBodyLimited(c, syncPushSchema, maxBytes);

  if (body.schemaVersion !== SYNC_SCHEMA_VERSION) {
    throw APIError.validationFailed(`schemaVersion must be ${SYNC_SCHEMA_VERSION}`);
  }

  const total = countSyncChanges(body.changes);
  const maxRecords = positiveInt(c.env.MAX_BATCH_RECORDS, DEFAULT_MAX_BATCH_RECORDS);
  if (total > maxRecords) {
    throw APIError.payloadTooLarge(`batch contains ${total} records; limit is ${maxRecords}`);
  }

  const result = await pushSyncChanges(c.env.DB, principal.accountId, body, { photos: c.env.PHOTOS });
  c.header('Cache-Control', 'no-store');
  return c.json(result, 200);
});
