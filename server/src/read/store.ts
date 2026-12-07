/**
 * 读取端点的 SQL 与 DTO（Sprint 2B2B）。
 *
 * - 所有查询都带 `account_id`（来自鉴权上下文），跨账户数据不可见。
 * - 列表默认排除软删墓碑；导出 `includeDeleted=true` 时既含墓碑，也在每条记录上带 `deletedAt`。
 * - 分页用 `(sortKey, id)` keyset + `LIMIT ?+1` 判是否有下一页，不用 OFFSET。
 * - DTO 不含 `account_id`、R2 key 或任何凭据；照片只给相对 URL 与元数据。
 */
import { listPhotoRows, type PhotoRow } from '../db';
import { isoOrNull, toIso } from '../util/time';
import { encodeCursor, type CursorKind, type CursorValue, type Page } from './query';

/* ------------------------------------------------------------------ *
 * D1 行类型（读取用；写入侧行类型留在 db.ts / sync/store.ts）
 * ------------------------------------------------------------------ */

interface DeletedColumn {
  deleted_at_ms: number | null;
}

export interface MealRow extends DeletedColumn {
  account_id: string;
  id: string;
  occurred_at_ms: number;
  business_day: string;
  meal_type: string;
  name: string;
  client_updated_at_ms: number;
  server_updated_at_ms: number;
}

interface FoodItemRow {
  account_id: string;
  id: string;
  meal_id: string;
  name: string;
  calories: number;
  protein: number;
  carbs: number;
  fat: number;
  source: string | null;
  position: number;
}

export interface WeightRow extends DeletedColumn {
  account_id: string;
  id: string;
  occurred_at_ms: number;
  weight_kg: number;
  client_updated_at_ms: number;
  server_updated_at_ms: number;
}

export interface JournalRow extends DeletedColumn {
  account_id: string;
  id: string;
  business_day: string;
  date_ms: number;
  text: string;
  client_updated_at_ms: number;
  server_updated_at_ms: number;
}

export interface AdviceRow extends DeletedColumn {
  account_id: string;
  id: string;
  business_day: string;
  date_ms: number;
  content: string;
  generated_at_ms: number;
  model_tag: string;
  channel: string;
  client_updated_at_ms: number;
  server_updated_at_ms: number;
}

export interface HealthSnapshotRow extends DeletedColumn {
  account_id: string;
  id: string;
  date_ms: number;
  healthkit_json: string | null;
  garmin_json: string | null;
  synced_at_ms: number;
  client_updated_at_ms: number;
  server_updated_at_ms: number;
}

export interface WorkoutRow extends DeletedColumn {
  account_id: string;
  id: string;
  snapshot_date_ms: number;
  uuid: string;
  activity_type: string;
  duration_minutes: number;
  energy_kcal: number | null;
  start_at_ms: number;
  client_updated_at_ms: number;
  server_updated_at_ms: number;
}

/* ------------------------------------------------------------------ *
 * DTO
 * ------------------------------------------------------------------ */

export interface FoodItemDto {
  id: string;
  name: string;
  calories: number;
  protein: number;
  carbs: number;
  fat: number;
  source: string | null;
}

export interface MealPhotoDto {
  index: number;
  contentType: string;
  sizeBytes: number;
  sha256: string;
  /** 相对路径；取二进制要带 key（不是公开 URL，不含 R2 key）。 */
  url: string;
}

export interface MealDto {
  id: string;
  occurredAt: string;
  businessDay: string;
  mealType: string;
  name: string;
  items: FoodItemDto[];
  photos: MealPhotoDto[];
  clientUpdatedAt: string;
  serverUpdatedAt: string;
  /** 仅导出 `includeDeleted=true` 时出现。 */
  deletedAt?: string | null;
}

export interface WeightDto {
  id: string;
  occurredAt: string;
  weightKg: number;
  clientUpdatedAt: string;
  serverUpdatedAt: string;
  deletedAt?: string | null;
}

export interface JournalDto {
  id: string;
  businessDay: string;
  date: string;
  text: string;
  clientUpdatedAt: string;
  serverUpdatedAt: string;
  deletedAt?: string | null;
}

export interface AdviceDto {
  id: string;
  businessDay: string;
  date: string;
  content: string;
  generatedAt: string;
  modelTag: string;
  channel: string;
  clientUpdatedAt: string;
  serverUpdatedAt: string;
  deletedAt?: string | null;
}

export interface WorkoutDto {
  id: string;
  uuid: string;
  activityType: string;
  durationMinutes: number;
  energyKcal: number | null;
  startAt: string;
  clientUpdatedAt: string;
  serverUpdatedAt: string;
  deletedAt?: string | null;
}

export interface HealthSnapshotDto {
  id: string;
  date: string;
  healthKit: Record<string, unknown> | null;
  garmin: Record<string, unknown> | null;
  workouts: WorkoutDto[];
  syncedAt: string;
  clientUpdatedAt: string;
  serverUpdatedAt: string;
  deletedAt?: string | null;
}

/* ------------------------------------------------------------------ *
 * 查询构造
 * ------------------------------------------------------------------ */

interface TableSpec {
  table: string;
  /** 主排序键（DESC），与 `id DESC` 组成游标。 */
  sortColumn: string;
}

/** 表名/列名都是内部常量，不接受客户端输入（无 SQL 注入面）。 */
const TABLES: Record<CursorKind, TableSpec> = {
  meals: { table: 'meals', sortColumn: 'business_day' },
  weights: { table: 'weights', sortColumn: 'occurred_at_ms' },
  journals: { table: 'journals', sortColumn: 'business_day' },
  advices: { table: 'advices', sortColumn: 'business_day' },
  healthSnapshots: { table: 'health_snapshots', sortColumn: 'date_ms' },
  workouts: { table: 'workouts', sortColumn: 'start_at_ms' },
};

interface SqlFilter {
  sql: string;
  params: (string | number)[];
}

export interface PageQuery {
  limit: number;
  cursor: CursorValue | null;
}

const IN_CHUNK = 90;

function placeholders(count: number): string {
  return new Array(count).fill('?').join(', ');
}

function chunk<T>(values: readonly T[]): T[][] {
  const groups: T[][] = [];
  for (let index = 0; index < values.length; index += IN_CHUNK) groups.push(values.slice(index, index + IN_CHUNK));
  return groups;
}

function startOfUtcDayMs(ms: number): number {
  const date = new Date(ms);
  return Date.UTC(date.getUTCFullYear(), date.getUTCMonth(), date.getUTCDate());
}

function nextCursorFor<Row extends { id: string }>(
  kind: CursorKind,
  rows: readonly Row[],
  hasMore: boolean,
  sortKey: (row: Row) => string | number,
): string | null {
  if (!hasMore) return null;
  const last = rows[rows.length - 1];
  if (!last) return null;
  return encodeCursor(kind, sortKey(last), last.id);
}

function pageOf<Row extends { id: string }, Dto>(
  kind: CursorKind,
  rows: readonly Row[],
  hasMore: boolean,
  limit: number,
  sortKey: (row: Row) => string | number,
  map: (row: Row) => Dto,
): Page<Dto> {
  return {
    items: rows.map(map),
    nextCursor: nextCursorFor(kind, rows, hasMore, sortKey),
    limit,
  };
}

/** 读取一页行（`LIMIT limit+1` 判定是否有下一页）。 */
async function selectPage<Row>(
  db: D1Database,
  kind: CursorKind,
  accountId: string,
  page: PageQuery,
  filters: readonly SqlFilter[] = [],
  includeDeleted = false,
): Promise<{ rows: Row[]; hasMore: boolean }> {
  const spec = TABLES[kind];
  const clauses = ['account_id = ?'];
  const params: (string | number)[] = [accountId];

  if (!includeDeleted) clauses.push('deleted_at_ms IS NULL');
  for (const filter of filters) {
    clauses.push(filter.sql);
    params.push(...filter.params);
  }
  if (page.cursor) {
    clauses.push(`(${spec.sortColumn} < ? OR (${spec.sortColumn} = ? AND id < ?))`);
    params.push(page.cursor.sortKey, page.cursor.sortKey, page.cursor.id);
  }

  const sql = `SELECT * FROM ${spec.table} WHERE ${clauses.join(' AND ')}
                ORDER BY ${spec.sortColumn} DESC, id DESC
                LIMIT ?`;
  params.push(page.limit + 1);

  const { results } = await db.prepare(sql).bind(...params).all<Row>();
  const rows = results ?? [];
  const hasMore = rows.length > page.limit;
  return { rows: hasMore ? rows.slice(0, page.limit) : rows, hasMore };
}

/**
 * 全量读取（导出用，不分页）。
 * MVP 全量导出；大账户的流式/分批留 Sprint 2C（见 README）。
 */
async function selectAll<Row>(
  db: D1Database,
  kind: CursorKind,
  accountId: string,
  includeDeleted: boolean,
  filters: readonly SqlFilter[] = [],
): Promise<Row[]> {
  const spec = TABLES[kind];
  const clauses = ['account_id = ?'];
  const params: (string | number)[] = [accountId];
  if (!includeDeleted) clauses.push('deleted_at_ms IS NULL');
  for (const filter of filters) {
    clauses.push(filter.sql);
    params.push(...filter.params);
  }
  const sql = `SELECT * FROM ${spec.table} WHERE ${clauses.join(' AND ')}
                ORDER BY ${spec.sortColumn} DESC, id DESC`;
  const { results } = await db.prepare(sql).bind(...params).all<Row>();
  return results ?? [];
}

/* ------------------------------------------------------------------ *
 * 子行：food_items / photos
 * ------------------------------------------------------------------ */

async function loadFoodItems(
  db: D1Database,
  accountId: string,
  mealIds: readonly string[],
): Promise<Map<string, FoodItemDto[]>> {
  const ids = [...new Set(mealIds)];
  const byMeal = new Map<string, FoodItemDto[]>();
  for (const group of chunk(ids)) {
    const { results } = await db
      .prepare(
        `SELECT id, meal_id, name, calories, protein, carbs, fat, source, position
           FROM food_items
          WHERE account_id = ? AND meal_id IN (${placeholders(group.length)})
          ORDER BY position ASC`,
      )
      .bind(accountId, ...group)
      .all<Omit<FoodItemRow, 'account_id'>>();
    for (const row of results ?? []) {
      const item: FoodItemDto = {
        id: row.id,
        name: row.name,
        calories: row.calories,
        protein: row.protein,
        carbs: row.carbs,
        fat: row.fat,
        source: row.source,
      };
      const sibling = byMeal.get(row.meal_id);
      if (sibling) sibling.push(item);
      else byMeal.set(row.meal_id, [item]);
    }
  }
  return byMeal;
}

function photoDto(mealId: string, row: PhotoRow): MealPhotoDto {
  return {
    index: row.idx,
    contentType: row.content_type,
    sizeBytes: row.size_bytes,
    sha256: row.sha256,
    url: `/v1/meals/${mealId}/photos/${row.idx}`,
  };
}

async function loadMealPhotos(
  db: D1Database,
  accountId: string,
  mealIds: readonly string[],
): Promise<Map<string, MealPhotoDto[]>> {
  const byMeal = new Map<string, MealPhotoDto[]>();
  for (const row of await listPhotoRows(db, accountId, mealIds)) {
    const dto = photoDto(row.meal_id, row);
    const sibling = byMeal.get(row.meal_id);
    if (sibling) sibling.push(dto);
    else byMeal.set(row.meal_id, [dto]);
  }
  for (const photos of byMeal.values()) photos.sort((left, right) => left.index - right.index);
  return byMeal;
}

/* ------------------------------------------------------------------ *
 * 行 → DTO
 * ------------------------------------------------------------------ */

/** 导出的 `includeDeleted=true` 才在每条上带 `deletedAt`（列表/详情不带）。 */
function deletedField(row: DeletedColumn, includeDeleted: boolean): { deletedAt?: string | null } {
  return includeDeleted ? { deletedAt: isoOrNull(row.deleted_at_ms) } : {};
}

function mealDto(
  row: MealRow,
  items: FoodItemDto[],
  photos: MealPhotoDto[],
  includeDeleted: boolean,
): MealDto {
  return {
    id: row.id,
    occurredAt: toIso(row.occurred_at_ms),
    businessDay: row.business_day,
    mealType: row.meal_type,
    name: row.name,
    items,
    photos,
    clientUpdatedAt: toIso(row.client_updated_at_ms),
    serverUpdatedAt: toIso(row.server_updated_at_ms),
    ...deletedField(row, includeDeleted),
  };
}

function weightDto(row: WeightRow, includeDeleted: boolean): WeightDto {
  return {
    id: row.id,
    occurredAt: toIso(row.occurred_at_ms),
    weightKg: row.weight_kg,
    clientUpdatedAt: toIso(row.client_updated_at_ms),
    serverUpdatedAt: toIso(row.server_updated_at_ms),
    ...deletedField(row, includeDeleted),
  };
}

function journalDto(row: JournalRow, includeDeleted: boolean): JournalDto {
  return {
    id: row.id,
    businessDay: row.business_day,
    date: toIso(row.date_ms),
    text: row.text,
    clientUpdatedAt: toIso(row.client_updated_at_ms),
    serverUpdatedAt: toIso(row.server_updated_at_ms),
    ...deletedField(row, includeDeleted),
  };
}

function adviceDto(row: AdviceRow, includeDeleted: boolean): AdviceDto {
  return {
    id: row.id,
    businessDay: row.business_day,
    date: toIso(row.date_ms),
    content: row.content,
    generatedAt: toIso(row.generated_at_ms),
    modelTag: row.model_tag,
    channel: row.channel,
    clientUpdatedAt: toIso(row.client_updated_at_ms),
    serverUpdatedAt: toIso(row.server_updated_at_ms),
    ...deletedField(row, includeDeleted),
  };
}

function workoutDto(row: WorkoutRow, includeDeleted: boolean): WorkoutDto {
  return {
    id: row.id,
    uuid: row.uuid,
    activityType: row.activity_type,
    durationMinutes: row.duration_minutes,
    energyKcal: row.energy_kcal,
    startAt: toIso(row.start_at_ms),
    clientUpdatedAt: toIso(row.client_updated_at_ms),
    serverUpdatedAt: toIso(row.server_updated_at_ms),
    ...deletedField(row, includeDeleted),
  };
}

/** 损坏 JSON 降级为 null（不 500）；只记事件名，不记录健康正文。 */
function parseJsonObject(raw: string | null): Record<string, unknown> | null {
  if (raw === null || raw === '') return null;
  try {
    const parsed: unknown = JSON.parse(raw);
    if (typeof parsed === 'object' && parsed !== null && !Array.isArray(parsed)) {
      return parsed as Record<string, unknown>;
    }
    console.warn(JSON.stringify({ level: 'warn', event: 'health_snapshot_json_corrupt' }));
    return null;
  } catch {
    console.warn(JSON.stringify({ level: 'warn', event: 'health_snapshot_json_corrupt' }));
    return null;
  }
}

/** 按快照归属日（UTC 自然日）批量取运动；快照之间互不串数据。 */
async function loadWorkoutsByDay(
  db: D1Database,
  accountId: string,
  days: readonly number[],
  includeDeleted: boolean,
): Promise<Map<number, WorkoutDto[]>> {
  const byDay = new Map<number, WorkoutDto[]>();
  const unique = [...new Set(days)];
  for (const group of chunk(unique)) {
    const where = includeDeleted
      ? `account_id = ? AND snapshot_date_ms IN (${placeholders(group.length)})`
      : `account_id = ? AND deleted_at_ms IS NULL AND snapshot_date_ms IN (${placeholders(group.length)})`;
    const { results } = await db
      .prepare(`SELECT * FROM workouts WHERE ${where} ORDER BY start_at_ms ASC, id ASC`)
      .bind(accountId, ...group)
      .all<WorkoutRow>();
    for (const row of results ?? []) {
      const dto = workoutDto(row, includeDeleted);
      const sibling = byDay.get(row.snapshot_date_ms);
      if (sibling) sibling.push(dto);
      else byDay.set(row.snapshot_date_ms, [dto]);
    }
  }
  return byDay;
}

function snapshotDto(
  row: HealthSnapshotRow,
  workouts: WorkoutDto[],
  includeDeleted: boolean,
): HealthSnapshotDto {
  return {
    id: row.id,
    date: toIso(row.date_ms),
    healthKit: parseJsonObject(row.healthkit_json),
    garmin: parseJsonObject(row.garmin_json),
    workouts,
    syncedAt: toIso(row.synced_at_ms),
    clientUpdatedAt: toIso(row.client_updated_at_ms),
    serverUpdatedAt: toIso(row.server_updated_at_ms),
    ...deletedField(row, includeDeleted),
  };
}

/* ------------------------------------------------------------------ *
 * 列表查询（GET /v1/*）
 * ------------------------------------------------------------------ */

export interface BusinessDayFilter {
  page: PageQuery;
  businessDayFrom?: string | null;
  businessDayTo?: string | null;
}

export interface InstantFilter {
  page: PageQuery;
  fromMs?: number | null;
  toMs?: number | null;
}

function businessDayFilters(filter: BusinessDayFilter): SqlFilter[] {
  const filters: SqlFilter[] = [];
  if (filter.businessDayFrom) filters.push({ sql: 'business_day >= ?', params: [filter.businessDayFrom] });
  if (filter.businessDayTo) filters.push({ sql: 'business_day < ?', params: [filter.businessDayTo] });
  return filters;
}

function instantFilters(column: string, filter: InstantFilter): SqlFilter[] {
  const filters: SqlFilter[] = [];
  if (filter.fromMs !== null && filter.fromMs !== undefined) {
    filters.push({ sql: `${column} >= ?`, params: [filter.fromMs] });
  }
  if (filter.toMs !== null && filter.toMs !== undefined) {
    filters.push({ sql: `${column} < ?`, params: [filter.toMs] });
  }
  return filters;
}

export async function listMeals(
  db: D1Database,
  accountId: string,
  filter: BusinessDayFilter,
): Promise<Page<MealDto>> {
  const { rows, hasMore } = await selectPage<MealRow>(db, 'meals', accountId, filter.page, businessDayFilters(filter));
  const ids = rows.map((row) => row.id);
  const [items, photos] = await Promise.all([
    loadFoodItems(db, accountId, ids),
    loadMealPhotos(db, accountId, ids),
  ]);
  return pageOf('meals', rows, hasMore, filter.page.limit, (row) => row.business_day, (row) =>
    mealDto(row, items.get(row.id) ?? [], photos.get(row.id) ?? [], false),
  );
}

export async function getMeal(db: D1Database, accountId: string, mealId: string): Promise<MealDto | null> {
  const row = await db
    .prepare('SELECT * FROM meals WHERE account_id = ? AND id = ? AND deleted_at_ms IS NULL')
    .bind(accountId, mealId)
    .first<MealRow>();
  if (!row) return null;
  const [items, photos] = await Promise.all([
    loadFoodItems(db, accountId, [row.id]),
    loadMealPhotos(db, accountId, [row.id]),
  ]);
  return mealDto(row, items.get(row.id) ?? [], photos.get(row.id) ?? [], false);
}

export async function listWeights(
  db: D1Database,
  accountId: string,
  filter: InstantFilter,
): Promise<Page<WeightDto>> {
  const { rows, hasMore } = await selectPage<WeightRow>(
    db,
    'weights',
    accountId,
    filter.page,
    instantFilters('occurred_at_ms', filter),
  );
  return pageOf('weights', rows, hasMore, filter.page.limit, (row) => row.occurred_at_ms, (row) =>
    weightDto(row, false),
  );
}

export async function listJournals(
  db: D1Database,
  accountId: string,
  filter: BusinessDayFilter,
): Promise<Page<JournalDto>> {
  const { rows, hasMore } = await selectPage<JournalRow>(
    db,
    'journals',
    accountId,
    filter.page,
    businessDayFilters(filter),
  );
  return pageOf('journals', rows, hasMore, filter.page.limit, (row) => row.business_day, (row) =>
    journalDto(row, false),
  );
}

export interface AdviceFilter extends BusinessDayFilter {
  channel?: string | null;
}

export async function listAdvices(
  db: D1Database,
  accountId: string,
  filter: AdviceFilter,
): Promise<Page<AdviceDto>> {
  const filters = businessDayFilters(filter);
  if (filter.channel) filters.push({ sql: 'channel = ?', params: [filter.channel] });
  const { rows, hasMore } = await selectPage<AdviceRow>(db, 'advices', accountId, filter.page, filters);
  return pageOf('advices', rows, hasMore, filter.page.limit, (row) => row.business_day, (row) =>
    adviceDto(row, false),
  );
}

export async function listHealthSnapshots(
  db: D1Database,
  accountId: string,
  filter: InstantFilter,
): Promise<Page<HealthSnapshotDto>> {
  const { rows, hasMore } = await selectPage<HealthSnapshotRow>(
    db,
    'healthSnapshots',
    accountId,
    filter.page,
    instantFilters('date_ms', filter),
  );
  const workouts = await loadWorkoutsByDay(
    db,
    accountId,
    rows.map((row) => startOfUtcDayMs(row.date_ms)),
    false,
  );
  return pageOf('healthSnapshots', rows, hasMore, filter.page.limit, (row) => row.date_ms, (row) =>
    snapshotDto(row, workouts.get(startOfUtcDayMs(row.date_ms)) ?? [], false),
  );
}

export async function listWorkouts(
  db: D1Database,
  accountId: string,
  filter: InstantFilter,
): Promise<Page<WorkoutDto>> {
  const { rows, hasMore } = await selectPage<WorkoutRow>(
    db,
    'workouts',
    accountId,
    filter.page,
    instantFilters('start_at_ms', filter),
  );
  return pageOf('workouts', rows, hasMore, filter.page.limit, (row) => row.start_at_ms, (row) =>
    workoutDto(row, false),
  );
}

/* ------------------------------------------------------------------ *
 * 全量导出（GET /v1/export）
 * ------------------------------------------------------------------ */

export interface ExportData {
  meals: MealDto[];
  weights: WeightDto[];
  journals: JournalDto[];
  advices: AdviceDto[];
  healthSnapshots: HealthSnapshotDto[];
  workouts: WorkoutDto[];
}

export interface ExportOptions {
  includeDeleted: boolean;
}

/**
 * 导出账户全部业务数据（不含任何凭据、`account_id`、R2 key）。
 *
 * `includeDeleted=false`（默认）只给未软删的行；`true` 时含墓碑且每条带 `deletedAt`。
 * 照片只给元数据 + 相对 URL，**永不**内联二进制。
 */
export async function exportAccount(
  db: D1Database,
  accountId: string,
  options: ExportOptions,
): Promise<ExportData> {
  const includeDeleted = options.includeDeleted;

  const [mealRows, weightRows, journalRows, adviceRows, snapshotRows, workoutRows] = await Promise.all([
    selectAll<MealRow>(db, 'meals', accountId, includeDeleted),
    selectAll<WeightRow>(db, 'weights', accountId, includeDeleted),
    selectAll<JournalRow>(db, 'journals', accountId, includeDeleted),
    selectAll<AdviceRow>(db, 'advices', accountId, includeDeleted),
    selectAll<HealthSnapshotRow>(db, 'healthSnapshots', accountId, includeDeleted),
    selectAll<WorkoutRow>(db, 'workouts', accountId, includeDeleted),
  ]);

  const mealIds = mealRows.map((row) => row.id);
  const [items, photos, workoutsByDay] = await Promise.all([
    loadFoodItems(db, accountId, mealIds),
    loadMealPhotos(db, accountId, mealIds),
    loadWorkoutsByDay(
      db,
      accountId,
      snapshotRows.map((row) => startOfUtcDayMs(row.date_ms)),
      includeDeleted,
    ),
  ]);

  return {
    meals: mealRows.map((row) =>
      mealDto(row, items.get(row.id) ?? [], photos.get(row.id) ?? [], includeDeleted),
    ),
    weights: weightRows.map((row) => weightDto(row, includeDeleted)),
    journals: journalRows.map((row) => journalDto(row, includeDeleted)),
    advices: adviceRows.map((row) => adviceDto(row, includeDeleted)),
    healthSnapshots: snapshotRows.map((row) =>
      snapshotDto(row, workoutsByDay.get(startOfUtcDayMs(row.date_ms)) ?? [], includeDeleted),
    ),
    workouts: workoutRows.map((row) => workoutDto(row, includeDeleted)),
  };
}
