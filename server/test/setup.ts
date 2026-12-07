import { applyD1Migrations, env } from 'cloudflare:test';
import { beforeEach } from 'vitest';
import { resetRateLimits } from '../src/rate-limit';

// 用真实 migration 建表（同时校验 0001_init.sql 可执行）。
await applyD1Migrations(env.DB, env.TEST_MIGRATIONS);

/** 测试之间清空业务表，让每个用例从空库开始（不依赖框架的 storage 隔离行为）。 */
const TABLES = [
  'photos',
  'food_items',
  'meals',
  'workouts',
  'health_snapshots',
  'advices',
  'journals',
  'weights',
  'api_clients',
  'devices',
  'auth_identities',
  'sync_batches',
  'accounts',
] as const;

export async function clearDatabase(): Promise<void> {
  await env.DB.batch(TABLES.map((table) => env.DB.prepare(`DELETE FROM ${table}`)));
}

beforeEach(async () => {
  resetRateLimits();
  await clearDatabase();
});
