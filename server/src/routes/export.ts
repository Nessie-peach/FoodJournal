/**
 * `GET /v1/export`：账户全量数据导出（Sprint 2B2B）。
 *
 * - 设备 key 需 `read:self`；client key 需**全部**读 scope
 *   （`read:meals` + `read:health` + `read:journal` + `read:advice` + `read:photos`）。
 * - 不含凭据（设备 key / client key / token 哈希 / Garmin 凭据）、不含 `account_id`、不含 R2 key。
 * - 照片只给元数据 + 相对 URL，永不内联二进制（`includePhotos` 目前不改变输出形状：
 *   `false`/`true` 都只给元数据 + URL，保留给未来 inline 策略）。
 * - `includeDeleted` 默认 false；true 时含软删墓碑并在每条记录上带 `deletedAt`。
 * - 不分页（MVP 全量）；大账户的流式导出留 Sprint 2C。
 */
import { Hono } from 'hono';
import { requireAuth, requireReadScope } from '../auth';
import type { AppEnv } from '../env';
import { BUSINESS_DAY_BOUNDARY_HOUR, READ_TIME_ZONE, parseBoolean } from '../read/query';
import { exportAccount } from '../read/store';
import { SCHEMA_VERSION } from '../version';

export const exportRoutes = new Hono<AppEnv>();

const EXPORT_SCOPES = ['read:meals', 'read:health', 'read:journal', 'read:advice', 'read:photos'] as const;

exportRoutes.get('/export', requireAuth, requireReadScope(...EXPORT_SCOPES), async (c) => {
  const principal = c.get('principal');
  const includeDeleted = parseBoolean(c.req.query('includeDeleted'), 'includeDeleted', false);
  // 只做参数校验：当前任何取值都不内联照片二进制。
  parseBoolean(c.req.query('includePhotos'), 'includePhotos', false);

  const data = await exportAccount(c.env.DB, principal.accountId, { includeDeleted });

  c.header('Cache-Control', 'no-store');
  return c.json(
    {
      schemaVersion: SCHEMA_VERSION,
      generatedAt: new Date().toISOString(),
      timeZone: READ_TIME_ZONE,
      businessDayBoundaryHour: BUSINESS_DAY_BOUNDARY_HOUR,
      data,
    },
    200,
  );
});
