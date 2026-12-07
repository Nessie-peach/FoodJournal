/**
 * 读取端点的查询参数与游标（Sprint 2B2B）。
 *
 * - `limit` 默认 100、最大 200；非法一律 `400 bad_request`。
 * - `cursor` 是不透明的 base64url(JSON{ v, t, k, id })：携带排序键与主键，
 *   SQL 用 `(sortKey, id)` 做 keyset 分页（不用 offset，滚动期间数据变化也不会重复/跳条）。
 * - 时间/业务日过滤：业务日 `YYYY-MM-DD`（`to` 排他）；时间用 ISO8601（`from` 含、`to` 排他）。
 * - 错误信息只带参数名，绝不回显参数值（游标里也不含任何账户信息）。
 */
import { APIError } from '../errors';
import { SCHEMA_VERSION } from '../version';

/** 服务端不知道客户端时区：业务日与 `timeZone` 由 App 计算/上传，服务端只做字符串比较。 */
export const READ_TIME_ZONE = 'UTC';
/** 业务日边界（凌晨 4 点）；仅用于告知客户端服务端约定，不参与计算。 */
export const BUSINESS_DAY_BOUNDARY_HOUR = 4;

export const DEFAULT_PAGE_LIMIT = 100;
export const MAX_PAGE_LIMIT = 200;

/** 游标绑定的资源类型：跨端点复用游标一律 400。 */
export type CursorKind = 'meals' | 'weights' | 'journals' | 'advices' | 'healthSnapshots' | 'workouts';

/** 业务日排序（TEXT）的实体；其余按 epoch ms 排序。 */
const BUSINESS_DAY_KINDS: ReadonlySet<CursorKind> = new Set<CursorKind>(['meals', 'journals', 'advices']);

const CURSOR_VERSION = 1;
const MAX_CURSOR_LENGTH = 512;
const BASE64URL = /^[A-Za-z0-9_-]+$/;
const BUSINESS_DAY = /^\d{4}-\d{2}-\d{2}$/;
const ISO_DATE_TIME = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})$/;

export interface CursorValue {
  /** 排序键：业务日字符串（YYYY-MM-DD）或 epoch ms。 */
  sortKey: string | number;
  id: string;
}

export interface Page<T> {
  items: T[];
  nextCursor: string | null;
  limit: number;
}

/* ------------------------------------------------------------------ *
 * 参数解析
 * ------------------------------------------------------------------ */

function invalid(name: string): APIError {
  return APIError.badRequest(`invalid query parameter: ${name}`);
}

function rawParam(value: string | undefined): string | null {
  if (value === undefined) return null;
  if (value.length === 0) return null;
  return value;
}

/** `limit`：1..200 的整数，缺省 100。 */
export function parseLimit(raw: string | undefined): number {
  const value = rawParam(raw);
  if (value === null) return DEFAULT_PAGE_LIMIT;
  if (!/^\d{1,4}$/.test(value)) throw invalid('limit');
  const limit = Number(value);
  if (limit < 1 || limit > MAX_PAGE_LIMIT) throw invalid('limit');
  return limit;
}

export function isBusinessDay(value: string): boolean {
  if (!BUSINESS_DAY.test(value)) return false;
  const ms = Date.parse(`${value}T00:00:00Z`);
  if (!Number.isFinite(ms)) return false;
  return new Date(ms).toISOString().slice(0, 10) === value;
}

/** `YYYY-MM-DD` 业务日；非法→400。 */
export function parseBusinessDay(raw: string | undefined, name: string): string | null {
  const value = rawParam(raw);
  if (value === null) return null;
  if (!isBusinessDay(value)) throw invalid(name);
  return value;
}

/** ISO8601（带时区）→ epoch ms；非法→400。 */
export function parseIsoInstant(raw: string | undefined, name: string): number | null {
  const value = rawParam(raw);
  if (value === null) return null;
  if (!ISO_DATE_TIME.test(value)) throw invalid(name);
  const ms = Date.parse(value);
  if (!Number.isFinite(ms)) throw invalid(name);
  return ms;
}

/** `true` / `false`（缺省取 fallback）；其他值→400。 */
export function parseBoolean(raw: string | undefined, name: string, fallback: boolean): boolean {
  const value = rawParam(raw);
  if (value === null) return fallback;
  if (value === 'true') return true;
  if (value === 'false') return false;
  throw invalid(name);
}

/** 建议渠道（与 iOS `DailyAdvice.Channel` 一致）。 */
export const ADVICE_CHANNELS = ['journal', 'exercise'] as const;
export type AdviceChannel = (typeof ADVICE_CHANNELS)[number];

export function parseAdviceChannel(raw: string | undefined): AdviceChannel | null {
  const value = rawParam(raw);
  if (value === null) return null;
  if (!(ADVICE_CHANNELS as readonly string[]).includes(value)) throw invalid('channel');
  return value as AdviceChannel;
}

/* ------------------------------------------------------------------ *
 * 游标编解码
 * ------------------------------------------------------------------ */

function toBase64Url(text: string): string {
  const bytes = new TextEncoder().encode(text);
  let binary = '';
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function fromBase64Url(raw: string): string {
  const padded = raw.replace(/-/g, '+').replace(/_/g, '/');
  const padding = padded.length % 4 === 0 ? '' : '='.repeat(4 - (padded.length % 4));
  const binary = atob(padded + padding);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index += 1) bytes[index] = binary.charCodeAt(index);
  return new TextDecoder('utf-8', { fatal: true, ignoreBOM: false }).decode(bytes);
}

/** 编码 `(sortKey, id)` 为不透明游标。 */
export function encodeCursor(kind: CursorKind, sortKey: string | number, id: string): string {
  return toBase64Url(JSON.stringify({ v: CURSOR_VERSION, t: kind, k: sortKey, id }));
}

/**
 * 解码游标；任何不合法（长度/字符集/base64/JSON/形状/跨资源类型）一律 400。
 * 游标里的 id 只用于比较，不参与鉴权：账户过滤始终来自鉴权上下文。
 */
export function decodeCursor(raw: string | undefined, kind: CursorKind): CursorValue | null {
  const value = rawParam(raw);
  if (value === null) return null;
  if (value.length > MAX_CURSOR_LENGTH || !BASE64URL.test(value)) throw invalid('cursor');

  let parsed: unknown;
  try {
    parsed = JSON.parse(fromBase64Url(value)) as unknown;
  } catch {
    throw invalid('cursor');
  }
  if (typeof parsed !== 'object' || parsed === null) throw invalid('cursor');

  const record = parsed as Record<string, unknown>;
  if (record.v !== CURSOR_VERSION || record.t !== kind) throw invalid('cursor');
  if (typeof record.id !== 'string' || record.id.length === 0 || record.id.length > 128) throw invalid('cursor');

  if (BUSINESS_DAY_KINDS.has(kind)) {
    if (typeof record.k !== 'string' || !isBusinessDay(record.k)) throw invalid('cursor');
    return { sortKey: record.k, id: record.id };
  }
  if (typeof record.k !== 'number' || !Number.isSafeInteger(record.k)) throw invalid('cursor');
  return { sortKey: record.k, id: record.id };
}

/* ------------------------------------------------------------------ *
 * 响应 envelope
 * ------------------------------------------------------------------ */

export interface ListEnvelope<T> {
  schemaVersion: number;
  generatedAt: string;
  timeZone: string;
  businessDayBoundaryHour: number;
  data: T[];
  page: { limit: number; nextCursor: string | null };
}

export interface ItemEnvelope<T> {
  schemaVersion: number;
  generatedAt: string;
  timeZone: string;
  businessDayBoundaryHour: number;
  data: T;
}

function envelopeBase(): Pick<ListEnvelope<never>, 'schemaVersion' | 'generatedAt' | 'timeZone' | 'businessDayBoundaryHour'> {
  return {
    schemaVersion: SCHEMA_VERSION,
    generatedAt: new Date().toISOString(),
    timeZone: READ_TIME_ZONE,
    businessDayBoundaryHour: BUSINESS_DAY_BOUNDARY_HOUR,
  };
}

/** 列表：`data` 为数组，`page.nextCursor` 为 null 表示没有下一页。 */
export function listEnvelope<T>(page: Page<T>): ListEnvelope<T> {
  return { ...envelopeBase(), data: page.items, page: { limit: page.limit, nextCursor: page.nextCursor } };
}

/** 详情：`data` 为对象（同一 envelope 前缀，不含 `page`）。 */
export function itemEnvelope<T>(item: T): ItemEnvelope<T> {
  return { ...envelopeBase(), data: item };
}
