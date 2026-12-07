/**
 * 账户删除（Sprint 2B2B）：`DELETE /v1/account`。
 *
 * 用户确认后立即**硬删**（不做 30 天墓碑；业务记录的删除仍由 push 软删）：
 * 1. 按 `{account_id}/` 前缀收集并删除 R2 照片对象；
 * 2. D1 一次性 batch 删除该账户的所有行（子表 → 父表 → accounts）。
 *
 * 顺序说明：先 R2 后 D1。若先删 D1，设备行随之消失，旧 key 立即 401，剩下的 R2 对象就再也没有
 * 任何人能删（违反"不要报告成功但留数据"）。反过来先删 R2 时若失败，D1 还没动，客户端用同一个
 * key 重试即可收敛；D1 若在 R2 之后失败，重试时 R2 列表已空，仍能删完 D1 行。
 *
 * 日志只记事件名与失败条数，不输出 key、账户 id 或健康正文。
 */
import { APIError } from '../errors';

/** 删除顺序：子表在前，`accounts`（主键列 `id`）最后。 */
const ACCOUNT_TABLES: readonly { table: string; column: string }[] = [
  { table: 'food_items', column: 'account_id' },
  { table: 'photos', column: 'account_id' },
  { table: 'meals', column: 'account_id' },
  { table: 'weights', column: 'account_id' },
  { table: 'journals', column: 'account_id' },
  { table: 'advices', column: 'account_id' },
  { table: 'health_snapshots', column: 'account_id' },
  { table: 'workouts', column: 'account_id' },
  { table: 'api_clients', column: 'account_id' },
  { table: 'devices', column: 'account_id' },
  { table: 'auth_identities', column: 'account_id' },
  { table: 'sync_batches', column: 'account_id' },
  { table: 'accounts', column: 'id' },
];

/** R2 批量删除单次上限（R2 允许一次最多 1000 个 key）。 */
const DELETE_BATCH = 500;

export interface DeleteAccountResult {
  deleted: true;
  accountId: string;
}

/** 账户专属前缀：`{account_id}/`（照片 key 的第一段，见 photos/store.ts）。 */
export function accountPhotoPrefix(accountId: string): string {
  return `${accountId}/`;
}

/** 收集要删的 R2 key；R2 列目录失败时抛出可重试错误（D1 尚未改动）。 */
async function listAccountPhotoKeys(bucket: R2Bucket, prefix: string): Promise<string[]> {
  const keys: string[] = [];
  let cursor: string | undefined;
  do {
    const listed = await bucket.list({ prefix, ...(cursor === undefined ? {} : { cursor }) });
    for (const object of listed.objects) keys.push(object.key);
    cursor = listed.truncated ? listed.cursor : undefined;
  } while (cursor !== undefined);
  return keys;
}

/** 删除 R2 对象；返回失败条数（不抛出，由调用方决定错误）。 */
async function deletePhotoObjects(bucket: R2Bucket, keys: readonly string[]): Promise<number> {
  let failed = 0;
  for (let index = 0; index < keys.length; index += DELETE_BATCH) {
    const group = keys.slice(index, index + DELETE_BATCH);
    try {
      await bucket.delete([...group]);
    } catch {
      failed += group.length;
    }
  }
  return failed;
}

/**
 * 硬删账户：R2 对象 + D1 全部行。
 *
 * 返回 `{ deleted: true, accountId }`；任何 R2 失败都抛 500 可重试错误，
 * 且此时 D1 未被改动，账户/设备 key 仍然可用，客户端重试可以继续。
 */
export async function deleteAccount(
  db: D1Database,
  bucket: R2Bucket,
  accountId: string,
  requestId?: string,
): Promise<DeleteAccountResult> {
  let keys: string[];
  try {
    keys = await listAccountPhotoKeys(bucket, accountPhotoPrefix(accountId));
  } catch {
    console.warn(
      JSON.stringify({
        level: 'warn',
        requestId,
        event: 'account_delete_photo_list_failed',
      }),
    );
    throw new APIError(500, 'internal_error', 'account deletion failed while listing stored photos; retry the request');
  }

  const failed = await deletePhotoObjects(bucket, keys);
  if (failed > 0) {
    console.warn(
      JSON.stringify({
        level: 'warn',
        requestId,
        event: 'account_delete_photo_cleanup_failed',
        failed,
      }),
    );
    throw new APIError(
      500,
      'internal_error',
      'account deletion failed while removing stored photos; retry the request',
    );
  }

  await db.batch(ACCOUNT_TABLES.map((entry) => db.prepare(`DELETE FROM ${entry.table} WHERE ${entry.column} = ?`).bind(accountId)));

  return { deleted: true, accountId };
}
