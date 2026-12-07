/// <reference types="@cloudflare/vitest-plugin/types" />
import type { Env as WorkerEnv } from '../src/env';

/**
 * `cloudflare:test` 的 `env` 类型是 `Cloudflare.Env`（见 @cloudflare/workers-types），
 * 这里把 Worker 绑定与本测试专用的 TEST_MIGRATIONS 合并进去。
 */
declare global {
  namespace Cloudflare {
    interface Env extends WorkerEnv {
      TEST_MIGRATIONS: { name: string; queries: string[] }[];
    }
  }
}

export {};
