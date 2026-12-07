/** 无需鉴权的健康检查；不返回任何用户数据或 secret。 */
import { Hono } from 'hono';
import type { AppEnv } from '../env';
import { nowMs, toIso } from '../util/time';
import { MIN_APP_VERSION, SCHEMA_VERSION } from '../version';

export const healthRoutes = new Hono<AppEnv>();

healthRoutes.get('/health', (c) => {
  c.header('Cache-Control', 'no-store');
  return c.json({
    status: 'ok',
    schemaVersion: SCHEMA_VERSION,
    serverTime: toIso(nowMs()),
    minAppVersion: MIN_APP_VERSION,
  });
});
