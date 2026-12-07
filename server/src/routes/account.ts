/**
 * `DELETE /v1/account`：删除自己的账户（硬删 D1 行 + R2 对象）。
 *
 * - 必须**设备 key** + `account:delete`；client key、scope 不足一律 403。
 * - 只能删鉴权上下文里的账户；不接受 body/query 的 accountId。
 * - 成功后旧设备 key / client key 立即 401（行已不存在），重复删除同样是 401。
 * - R2 清理失败返回可重试的 500，且不删 D1（见 account/store.ts 的顺序说明）。
 */
import { Hono } from 'hono';
import { deleteAccount } from '../account/store';
import { requireAuth, requireDevice, requireScope } from '../auth';
import type { AppEnv } from '../env';

export const accountRoutes = new Hono<AppEnv>();

accountRoutes.delete('/account', requireAuth, requireDevice, requireScope('account:delete'), async (c) => {
  const principal = c.get('principal');
  const result = await deleteAccount(c.env.DB, c.env.PHOTOS, principal.accountId, c.get('requestId'));
  c.header('Cache-Control', 'no-store');
  return c.json(result, 200);
});
