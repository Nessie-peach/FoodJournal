/**
 * 餐食照片：D1 `photos` 行 + R2 私有对象（Sprint 2B2A）。
 *
 * - R2 key：`{account_id}/meals/{meal_id}/{index}/{sha256}.{ext}`；桶不公开，key 只在服务端使用，
 *   任何响应/日志都不输出完整 key。
 * - 只接受 JPEG / PNG；单张 ≤ `MAX_PHOTO_BYTES`（默认 5MB，路由层校验）。
 * - 替换与删除都清理旧 R2 对象：先写新对象再改 D1，D1 失败则回删新对象（不留孤儿）。
 * - 所有查询/写入都带 account_id（来自鉴权上下文），跨账户按不存在处理。
 */
import { deletePhotoRow, getPhotoRow, upsertPhotoRow, type PhotoRow } from '../db';

/** 照片下标上限（0–4，与 iOS `MealPhoto` 最多 5 张一致）。 */
export const PHOTO_MAX_INDEX = 4;

/** 单张照片字节上限默认值（5MB）。 */
export const DEFAULT_MAX_PHOTO_BYTES = 5 * 1024 * 1024;

const EXT_BY_CONTENT_TYPE = {
  'image/jpeg': 'jpg',
  'image/png': 'png',
} as const;

export type PhotoContentType = keyof typeof EXT_BY_CONTENT_TYPE;

/** 只认 `image/jpeg` / `image/png`（忽略参数与大小写）；其他返回 null（调用方 415）。 */
export function normalizePhotoContentType(raw: string | null | undefined): PhotoContentType | null {
  if (!raw) return null;
  const base = raw.split(';')[0]?.trim().toLowerCase() ?? '';
  return base in EXT_BY_CONTENT_TYPE ? (base as PhotoContentType) : null;
}

export function photoExtension(contentType: PhotoContentType): string {
  return EXT_BY_CONTENT_TYPE[contentType];
}

/** R2 key：账户与餐食隔离 + sha256 命名（同内容天然复用同一 key）。 */
export function photoR2Key(
  accountId: string,
  mealId: string,
  index: number,
  sha256: string,
  contentType: PhotoContentType,
): string {
  return `${accountId}/meals/${mealId}/${index}/${sha256}.${photoExtension(contentType)}`;
}

/** SHA-256(hex, lowercase)。 */
export async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', bytes);
  const view = new Uint8Array(digest);
  let hex = '';
  for (const byte of view) hex += byte.toString(16).padStart(2, '0');
  return hex;
}

export type SavePhotoStatus = 'created' | 'replaced' | 'unchanged';

export interface SavePhotoResult {
  status: SavePhotoStatus;
  row: PhotoRow;
}

export interface SavePhotoInput {
  accountId: string;
  mealId: string;
  index: number;
  contentType: PhotoContentType;
  bytes: Uint8Array;
  /** 已由调用方校验（Content-Length / 实际字节数 / X-Content-SHA256 一致性）。 */
  sha256: string;
  nowMs: number;
}

/**
 * 写入/替换一张照片。
 *
 * 1. 同 index 已有同 sha256 + 同类型 → 幂等返回（不重复写 R2）。
 * 2. 否则先 `put` 新对象，再 upsert D1 行；D1 失败时删除新对象后抛错（无孤儿）。
 * 3. D1 写成功后删除**旧** R2 key（best-effort，失败只记 warn，不影响响应）。
 */
export async function savePhoto(
  db: D1Database,
  bucket: R2Bucket,
  input: SavePhotoInput,
): Promise<SavePhotoResult> {
  const existing = await getPhotoRow(db, input.accountId, input.mealId, input.index);
  if (existing && existing.sha256 === input.sha256 && existing.content_type === input.contentType) {
    return { status: 'unchanged', row: existing };
  }

  const key = photoR2Key(input.accountId, input.mealId, input.index, input.sha256, input.contentType);
  await bucket.put(key, input.bytes, {
    httpMetadata: { contentType: input.contentType, cacheControl: 'private, max-age=3600' },
    customMetadata: { sha256: input.sha256 },
  });

  try {
    await upsertPhotoRow(db, {
      accountId: input.accountId,
      mealId: input.mealId,
      index: input.index,
      r2Key: key,
      contentType: input.contentType,
      sizeBytes: input.bytes.byteLength,
      sha256: input.sha256,
      nowMs: input.nowMs,
    });
  } catch (error) {
    await deleteObjectQuietly(bucket, key);
    throw error;
  }

  if (existing && existing.r2_key !== key) {
    await deleteObjectQuietly(bucket, existing.r2_key);
  }

  return {
    status: existing ? 'replaced' : 'created',
    row: {
      account_id: input.accountId,
      meal_id: input.mealId,
      idx: input.index,
      r2_key: key,
      content_type: input.contentType,
      size_bytes: input.bytes.byteLength,
      sha256: input.sha256,
      created_at_ms: input.nowMs,
    },
  };
}

/**
 * 删除一张照片：先删 R2 对象再删 D1 行。
 * 这样中途失败时重复调用可以收敛（R2 删除本身幂等），不会留下孤儿对象；
 * 返回是否在 D1 里真的删到了行（false 表示本来就没了 → 路由返回 204 幂等）。
 */
export async function removePhoto(
  db: D1Database,
  bucket: R2Bucket,
  accountId: string,
  mealId: string,
  index: number,
): Promise<boolean> {
  const existing = await getPhotoRow(db, accountId, mealId, index);
  if (!existing) return false;

  await bucket.delete(existing.r2_key);
  const changes = await deletePhotoRow(db, accountId, mealId, index);
  return changes > 0;
}

/** 读对象字节；D1 行存在但对象缺失时返回 null（调用方按 404 处理并记日志）。 */
export async function readPhotoBytes(bucket: R2Bucket, row: PhotoRow): Promise<ArrayBuffer | null> {
  const object = await bucket.get(row.r2_key);
  if (!object) return null;
  return object.arrayBuffer();
}

/** best-effort 删除，失败只记事件名（不含 key/内容）。 */
async function deleteObjectQuietly(bucket: R2Bucket, key: string): Promise<void> {
  try {
    await bucket.delete(key);
  } catch {
    console.warn(JSON.stringify({ level: 'warn', event: 'photo_object_delete_failed' }));
  }
}
