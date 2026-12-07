/**
 * 只读列表/详情（Sprint 2B2B）。
 *
 * - scope：设备 key 需 `read:self`；client key 需对应的 `read:*`
 *   （meals→`read:meals`、weights/health-snapshots/workouts→`read:health`、
 *    journals→`read:journal`、advices→`read:advice`）。
 * - 账户隔离：所有查询都带鉴权上下文里的 account_id；详情跨账户/已软删一律 404，不泄露存在性。
 * - 分页：`limit`（默认 100，最大 200）+ `cursor`（同为 1-based 客户端行为应视为不透明）。
 * - 业务日由 App 计算上传，服务端不重算时区（`timeZone` 固定 `UTC` 并如实返回）。
 */
import { Hono } from 'hono';
import { requireAuth, requireReadScope } from '../auth';
import type { AppEnv } from '../env';
import { APIError } from '../errors';
import {
  decodeCursor,
  itemEnvelope,
  listEnvelope,
  parseAdviceChannel,
  parseBusinessDay,
  parseIsoInstant,
  parseLimit,
} from '../read/query';
import {
  getMeal,
  listAdvices,
  listHealthSnapshots,
  listJournals,
  listMeals,
  listWeights,
  listWorkouts,
} from '../read/store';

export const readRoutes = new Hono<AppEnv>();

function pageQuery(c: { req: { query: (name: string) => string | undefined } }, kind: Parameters<typeof decodeCursor>[1]) {
  return { limit: parseLimit(c.req.query('limit')), cursor: decodeCursor(c.req.query('cursor'), kind) };
}

readRoutes.get('/meals', requireAuth, requireReadScope('read:meals'), async (c) => {
  const principal = c.get('principal');
  const page = await listMeals(c.env.DB, principal.accountId, {
    page: pageQuery(c, 'meals'),
    businessDayFrom: parseBusinessDay(c.req.query('businessDayFrom'), 'businessDayFrom'),
    businessDayTo: parseBusinessDay(c.req.query('businessDayTo'), 'businessDayTo'),
  });
  c.header('Cache-Control', 'no-store');
  return c.json(listEnvelope(page), 200);
});

readRoutes.get('/meals/:id', requireAuth, requireReadScope('read:meals'), async (c) => {
  const principal = c.get('principal');
  const meal = await getMeal(c.env.DB, principal.accountId, c.req.param('id'));
  // 跨账户、已删除、不存在一律同一个 404：不泄露存在性。
  if (!meal) throw APIError.notFound('meal not found');
  c.header('Cache-Control', 'no-store');
  return c.json(itemEnvelope(meal), 200);
});

readRoutes.get('/weights', requireAuth, requireReadScope('read:health'), async (c) => {
  const principal = c.get('principal');
  const page = await listWeights(c.env.DB, principal.accountId, {
    page: pageQuery(c, 'weights'),
    fromMs: parseIsoInstant(c.req.query('from'), 'from'),
    toMs: parseIsoInstant(c.req.query('to'), 'to'),
  });
  c.header('Cache-Control', 'no-store');
  return c.json(listEnvelope(page), 200);
});

readRoutes.get('/journals', requireAuth, requireReadScope('read:journal'), async (c) => {
  const principal = c.get('principal');
  const page = await listJournals(c.env.DB, principal.accountId, {
    page: pageQuery(c, 'journals'),
    businessDayFrom: parseBusinessDay(c.req.query('businessDayFrom'), 'businessDayFrom'),
    businessDayTo: parseBusinessDay(c.req.query('businessDayTo'), 'businessDayTo'),
  });
  c.header('Cache-Control', 'no-store');
  return c.json(listEnvelope(page), 200);
});

readRoutes.get('/advices', requireAuth, requireReadScope('read:advice'), async (c) => {
  const principal = c.get('principal');
  const page = await listAdvices(c.env.DB, principal.accountId, {
    page: pageQuery(c, 'advices'),
    businessDayFrom: parseBusinessDay(c.req.query('businessDayFrom'), 'businessDayFrom'),
    businessDayTo: parseBusinessDay(c.req.query('businessDayTo'), 'businessDayTo'),
    channel: parseAdviceChannel(c.req.query('channel')),
  });
  c.header('Cache-Control', 'no-store');
  return c.json(listEnvelope(page), 200);
});

readRoutes.get('/health-snapshots', requireAuth, requireReadScope('read:health'), async (c) => {
  const principal = c.get('principal');
  const page = await listHealthSnapshots(c.env.DB, principal.accountId, {
    page: pageQuery(c, 'healthSnapshots'),
    fromMs: parseIsoInstant(c.req.query('from'), 'from'),
    toMs: parseIsoInstant(c.req.query('to'), 'to'),
  });
  c.header('Cache-Control', 'no-store');
  return c.json(listEnvelope(page), 200);
});

readRoutes.get('/workouts', requireAuth, requireReadScope('read:health'), async (c) => {
  const principal = c.get('principal');
  const page = await listWorkouts(c.env.DB, principal.accountId, {
    page: pageQuery(c, 'workouts'),
    fromMs: parseIsoInstant(c.req.query('from'), 'from'),
    toMs: parseIsoInstant(c.req.query('to'), 'to'),
  });
  c.header('Cache-Control', 'no-store');
  return c.json(listEnvelope(page), 200);
});
