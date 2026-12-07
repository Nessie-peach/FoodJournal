/** epoch ms ↔ ISO8601 工具。业务日（YYYY-MM-DD）由 App 计算后上传，服务端不重算。 */

export function nowMs(): number {
  return Date.now();
}

export function toIso(ms: number): string {
  return new Date(ms).toISOString();
}

export function isoOrNull(ms: number | null | undefined): string | null {
  return ms === null || ms === undefined ? null : toIso(ms);
}

/** 秒级 ISO8601（`2026-10-27T12:00:01Z`）：与 iOS 契约示例一致，不带毫秒。 */
export function toIsoSeconds(ms: number): string {
  return toIso(ms).replace(/\.\d{3}Z$/, 'Z');
}
