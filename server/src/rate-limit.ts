/**
 * 简单内存限流（本地/单 isolate 够用）。生产交给 Cloudflare WAF/Rate Limiting，
 * 或后续换 Durable Object。同一 IP 每小时 5 次注册（docs/下一阶段工作计划.md §6.2）。
 */
const REGISTER_RATE_LIMIT = 5;
const REGISTER_RATE_WINDOW_MS = 60 * 60 * 1000;
const MAX_BUCKETS = 10_000;

const registerBuckets = new Map<string, number[]>();

export interface RateLimitDecision {
  allowed: boolean;
  retryAfterSec: number;
}

export function checkRegisterRateLimit(ip: string, nowMs: number = Date.now()): RateLimitDecision {
  const windowStart = nowMs - REGISTER_RATE_WINDOW_MS;
  const hits = (registerBuckets.get(ip) ?? []).filter((timestamp) => timestamp > windowStart);

  if (hits.length >= REGISTER_RATE_LIMIT) {
    registerBuckets.set(ip, hits);
    const oldest = hits[0] ?? nowMs;
    const retryAfterSec = Math.max(1, Math.ceil((oldest + REGISTER_RATE_WINDOW_MS - nowMs) / 1000));
    return { allowed: false, retryAfterSec };
  }

  hits.push(nowMs);
  registerBuckets.set(ip, hits);
  if (registerBuckets.size > MAX_BUCKETS) pruneRegisterBuckets(windowStart);
  return { allowed: true, retryAfterSec: 0 };
}

/** 测试用：清空限流状态，避免测试间互相影响。 */
export function resetRateLimits(): void {
  registerBuckets.clear();
}

/** 限流键：优先 CF-Connecting-IP，其次 X-Forwarded-For 第一跳。 */
export function requestIp(headers: Headers): string {
  const cfIp = headers.get('CF-Connecting-IP');
  if (cfIp) return cfIp;
  const forwarded = headers.get('X-Forwarded-For');
  if (forwarded) {
    const first = forwarded.split(',')[0]?.trim();
    if (first) return first;
  }
  return 'unknown';
}

function pruneRegisterBuckets(windowStart: number): void {
  for (const [ip, hits] of registerBuckets) {
    if (hits.every((timestamp) => timestamp <= windowStart)) registerBuckets.delete(ip);
  }
}
