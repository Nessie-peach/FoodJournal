/// <reference types="@cloudflare/workers-types" />

/**
 * Worker 绑定与请求级 context 类型。
 * 密钥只从 env / secret 读取，绝不写进 wrangler.toml 或源码。
 */
export interface Env {
  DB: D1Database;
  PHOTOS: R2Bucket;
  REGISTRATION_TOKEN?: string;
  API_KEY_PEPPER?: string;
  ENVIRONMENT?: string;
  MAX_BATCH_RECORDS?: string;
  MAX_PAYLOAD_BYTES?: string;
  MAX_PHOTO_BYTES?: string;
}

/** 鉴权主体：设备 key（可写）或只读 client key。 */
export type PrincipalType = 'device' | 'client';

export interface AuthPrincipal {
  type: PrincipalType;
  /** devices.id / api_clients.id */
  id: string;
  accountId: string;
  scopes: string[];
  /** 展示用前缀，如 fjdev_ab12 */
  keyPrefix: string;
}

/** Hono 的 Env：绑定 + 变量。 */
export interface AppEnv {
  Bindings: Env;
  Variables: {
    principal: AuthPrincipal;
    requestId: string;
  };
}
