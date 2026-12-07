/**
 * `POST /v1/sync/push` 的 D1 写入逻辑。
 *
 * 语义（Sprint 2B1）：
 * - 幂等：`sync_batches(account_id,batch_id)` 命中时直接返回存储的响应。
 * - LWW：`client_updated_at_ms`（删除时还有 `deleted_at_ms`）较新的写入胜出；
 *   相等或更旧一律跳过，避免无意义写。
 * - 自然键：小记一日一篇、建议同日同渠道一条、健康快照一日一条；
 *   不同 id 撞自然键记 `conflicts` 并跳过。
 * - 餐食：父行 upsert 成功后删除旧 `food_items` 再按数组顺序插入（同一 batch 原子）。
 * - 删除：软删 `deleted_at_ms = max(existing, incoming)`；餐食同时清理子行（R2 对象留给 2B2）。
 * - 账户隔离：所有查询/写入都带鉴权上下文中的 account_id。
 */
import { listPhotoRows, type PhotoRow } from '../db';
import { APIError } from '../errors';
import { toIsoSeconds } from '../util/time';
import type {
  AdviceInput,
  DeletionInput,
  HealthSnapshotInput,
  JournalInput,
  MealInput,
  SyncChangesInput,
  SyncPushInput,
  SyncDeletionEntityType,
  WeightInput,
  WorkoutInput,
} from './schema';

export interface SyncAcceptedCounts {
  meals: number;
  weights: number;
  journals: number;
  advices: number;
  healthSnapshots: number;
  workouts: number;
  deletions: number;
}

export interface SyncPushResult {
  batchId: string;
  accepted: SyncAcceptedCounts;
  skipped: number;
  conflicts: number;
  serverTime: string;
}

interface EntityState {
  clientUpdatedAt: number;
  deletedAt: number | null;
}

interface JournalState extends EntityState {
  businessDay: string;
}

interface AdviceState extends EntityState {
  businessDay: string;
  channel: string;
}

interface SnapshotState extends EntityState {
  dateMs: number;
}

interface SyncState {
  meals: Map<string, EntityState>;
  weights: Map<string, EntityState>;
  journals: Map<string, JournalState>;
  advices: Map<string, AdviceState>;
  snapshots: Map<string, SnapshotState>;
  workouts: Map<string, EntityState>;
  /** mealId → 已有 photos 行（manifest 少图清理 / 餐食删除时的 R2 清理）。 */
  photos: Map<string, PhotoRow[]>;
}

interface PushCounts {
  accepted: SyncAcceptedCounts;
  skipped: number;
  conflicts: number;
}

interface PlanContext {
  db: D1Database;
  accountId: string;
  now: number;
  sentAtMs: number;
  statements: D1PreparedStatement[];
  counts: PushCounts;
  state: SyncState;
  /** 提交成功后要从 R2 删除的 key（旧照片/被清理的照片），提交失败则丢弃。 */
  stalePhotoKeys: string[];
}

interface LwwRow {
  id: string;
  client_updated_at_ms: number;
  deleted_at_ms: number | null;
}

interface JournalRow extends LwwRow {
  business_day: string;
}

interface AdviceRow extends JournalRow {
  channel: string;
}

interface SnapshotRow extends LwwRow {
  date_ms: number;
}

type LwwTable = 'meals' | 'weights' | 'journals' | 'advices' | 'health_snapshots' | 'workouts';

const IN_CHUNK = 90;

function placeholders(count: number): string {
  return new Array(count).fill('?').join(', ');
}

function chunk<T>(values: readonly T[]): T[][] {
  const groups: T[][] = [];
  for (let index = 0; index < values.length; index += IN_CHUNK) {
    groups.push(values.slice(index, index + IN_CHUNK));
  }
  return groups;
}

function parseMs(iso: string): number {
  return Date.parse(iso);
}

function toJsonText(value: unknown): string | null {
  return value === null || value === undefined ? null : JSON.stringify(value);
}

/** 以 UTC 自然日 00:00 作为运动归属日；仅用于查询，不参与唯一约束。 */
function startOfUtcDayMs(ms: number): number {
  const date = new Date(ms);
  return Date.UTC(date.getUTCFullYear(), date.getUTCMonth(), date.getUTCDate());
}

/** 新的写入是否应该覆盖旧行（严格大于才写；相等视为幂等重放）。 */
function shouldApply(prior: EntityState | undefined, incoming: number): boolean {
  if (!prior) return true;
  return incoming > Math.max(prior.clientUpdatedAt, prior.deletedAt ?? 0);
}

function stateOf(row: LwwRow): EntityState {
  return { clientUpdatedAt: row.client_updated_at_ms, deletedAt: row.deleted_at_ms };
}

function deletionIds(changes: SyncChangesInput, type: SyncDeletionEntityType): string[] {
  return changes.deletions.filter((deletion) => deletion.entityType === type).map((deletion) => deletion.id);
}

function union(...groups: readonly string[][]): string[] {
  return [...new Set(groups.flat())];
}

async function selectRows<T>(
  db: D1Database,
  sql: string,
  params: readonly (string | number)[],
): Promise<T[]> {
  const { results } = await db.prepare(sql).bind(...params).all<T>();
  return results ?? [];
}

async function loadLwwRows<T>(
  db: D1Database,
  table: LwwTable,
  accountId: string,
  ids: readonly string[],
  columns = 'id, client_updated_at_ms, deleted_at_ms',
): Promise<T[]> {
  const rows: T[] = [];
  for (const group of chunk([...new Set(ids)])) {
    rows.push(
      ...(await selectRows<T>(
        db,
        `SELECT ${columns} FROM ${table} WHERE account_id = ? AND id IN (${placeholders(group.length)})`,
        [accountId, ...group],
      )),
    );
  }
  return rows;
}

async function loadMealState(db: D1Database, accountId: string, ids: string[]): Promise<Map<string, EntityState>> {
  const state = new Map<string, EntityState>();
  for (const row of await loadLwwRows<LwwRow>(db, 'meals', accountId, ids)) {
    state.set(row.id, stateOf(row));
  }
  return state;
}

async function loadWeightState(db: D1Database, accountId: string, ids: string[]): Promise<Map<string, EntityState>> {
  const state = new Map<string, EntityState>();
  for (const row of await loadLwwRows<LwwRow>(db, 'weights', accountId, ids)) {
    state.set(row.id, stateOf(row));
  }
  return state;
}

async function loadWorkoutState(
  db: D1Database,
  accountId: string,
  ids: string[],
): Promise<Map<string, EntityState>> {
  const state = new Map<string, EntityState>();
  for (const row of await loadLwwRows<LwwRow>(db, 'workouts', accountId, ids)) {
    state.set(row.id, stateOf(row));
  }
  return state;
}

async function loadJournalState(
  db: D1Database,
  accountId: string,
  ids: string[],
  days: string[],
): Promise<Map<string, JournalState>> {
  const state = new Map<string, JournalState>();
  const merge = (row: JournalRow): void => {
    state.set(row.id, {
      businessDay: row.business_day,
      clientUpdatedAt: row.client_updated_at_ms,
      deletedAt: row.deleted_at_ms,
    });
  };

  for (const row of await loadLwwRows<JournalRow>(
    db,
    'journals',
    accountId,
    ids,
    'id, business_day, client_updated_at_ms, deleted_at_ms',
  )) {
    merge(row);
  }
  for (const group of chunk([...new Set(days)])) {
    const rows = await selectRows<JournalRow>(
      db,
      `SELECT id, business_day, client_updated_at_ms, deleted_at_ms
         FROM journals
        WHERE account_id = ? AND deleted_at_ms IS NULL AND business_day IN (${placeholders(group.length)})`,
      [accountId, ...group],
    );
    for (const row of rows) merge(row);
  }
  return state;
}

async function loadAdviceState(
  db: D1Database,
  accountId: string,
  ids: string[],
  days: string[],
): Promise<Map<string, AdviceState>> {
  const state = new Map<string, AdviceState>();
  const merge = (row: AdviceRow): void => {
    state.set(row.id, {
      businessDay: row.business_day,
      channel: row.channel,
      clientUpdatedAt: row.client_updated_at_ms,
      deletedAt: row.deleted_at_ms,
    });
  };

  for (const row of await loadLwwRows<AdviceRow>(
    db,
    'advices',
    accountId,
    ids,
    'id, business_day, channel, client_updated_at_ms, deleted_at_ms',
  )) {
    merge(row);
  }
  for (const group of chunk([...new Set(days)])) {
    const rows = await selectRows<AdviceRow>(
      db,
      `SELECT id, business_day, channel, client_updated_at_ms, deleted_at_ms
         FROM advices
        WHERE account_id = ? AND deleted_at_ms IS NULL AND business_day IN (${placeholders(group.length)})`,
      [accountId, ...group],
    );
    for (const row of rows) merge(row);
  }
  return state;
}

async function loadSnapshotState(
  db: D1Database,
  accountId: string,
  ids: string[],
  dates: number[],
): Promise<Map<string, SnapshotState>> {
  const state = new Map<string, SnapshotState>();
  const merge = (row: SnapshotRow): void => {
    state.set(row.id, {
      dateMs: row.date_ms,
      clientUpdatedAt: row.client_updated_at_ms,
      deletedAt: row.deleted_at_ms,
    });
  };

  for (const row of await loadLwwRows<SnapshotRow>(
    db,
    'health_snapshots',
    accountId,
    ids,
    'id, date_ms, client_updated_at_ms, deleted_at_ms',
  )) {
    merge(row);
  }
  for (const group of chunk([...new Set(dates)])) {
    const rows = await selectRows<SnapshotRow>(
      db,
      `SELECT id, date_ms, client_updated_at_ms, deleted_at_ms
         FROM health_snapshots
        WHERE account_id = ? AND deleted_at_ms IS NULL AND date_ms IN (${placeholders(group.length)})`,
      [accountId, ...group],
    );
    for (const row of rows) merge(row);
  }
  return state;
}

async function loadSyncState(
  db: D1Database,
  accountId: string,
  changes: SyncChangesInput,
  workoutIds: string[],
): Promise<SyncState> {
  const journals = changes.journals;
  const advices = changes.advices;
  const snapshots = changes.healthSnapshots;

  const [meals, weights, workouts, journalState, adviceState, snapshotState, photoRows] = await Promise.all([
    loadMealState(db, accountId, union(changes.meals.map((meal) => meal.id), deletionIds(changes, 'meal'))),
    loadWeightState(db, accountId, union(changes.weights.map((weight) => weight.id), deletionIds(changes, 'weight'))),
    loadWorkoutState(db, accountId, union(workoutIds, deletionIds(changes, 'workout'))),
    loadJournalState(
      db,
      accountId,
      union(journals.map((journal) => journal.id), deletionIds(changes, 'journal')),
      journals.map((journal) => journal.businessDay),
    ),
    loadAdviceState(
      db,
      accountId,
      union(advices.map((advice) => advice.id), deletionIds(changes, 'advice')),
      advices.map((advice) => advice.businessDay),
    ),
    loadSnapshotState(
      db,
      accountId,
      union(snapshots.map((snapshot) => snapshot.id), deletionIds(changes, 'healthSnapshot')),
      snapshots.map((snapshot) => parseMs(snapshot.date)),
    ),
    listPhotoRows(
      db,
      accountId,
      union(
        changes.meals.map((meal) => meal.id),
        deletionIds(changes, 'meal'),
      ),
    ),
  ]);

  const photos = new Map<string, PhotoRow[]>();
  for (const row of photoRows) {
    const sibling = photos.get(row.meal_id);
    if (sibling) sibling.push(row);
    else photos.set(row.meal_id, [row]);
  }

  return {
    meals,
    weights,
    journals: journalState,
    advices: adviceState,
    snapshots: snapshotState,
    workouts,
    photos,
  };
}

function upsertMealStatement(ctx: PlanContext, meal: MealInput): D1PreparedStatement {
  return ctx.db
    .prepare(
      `INSERT INTO meals
         (account_id, id, occurred_at_ms, business_day, meal_type, name,
          client_updated_at_ms, server_updated_at_ms, deleted_at_ms)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL)
       ON CONFLICT(account_id, id) DO UPDATE SET
         occurred_at_ms = excluded.occurred_at_ms,
         business_day = excluded.business_day,
         meal_type = excluded.meal_type,
         name = excluded.name,
         client_updated_at_ms = excluded.client_updated_at_ms,
         server_updated_at_ms = excluded.server_updated_at_ms,
         deleted_at_ms = NULL`,
    )
    .bind(
      ctx.accountId,
      meal.id,
      parseMs(meal.occurredAt),
      meal.businessDay,
      meal.mealType,
      meal.name,
      parseMs(meal.clientUpdatedAt),
      ctx.now,
    );
}

function planMeals(ctx: PlanContext, meals: MealInput[]): void {
  for (const meal of meals) {
    const clientUpdatedAt = parseMs(meal.clientUpdatedAt);
    if (!shouldApply(ctx.state.meals.get(meal.id), clientUpdatedAt)) {
      ctx.counts.skipped += 1;
      continue;
    }

    // 先删旧子行再插新子行：父行替换语义，避免残留已删除的菜品。
    ctx.statements.push(
      ctx.db.prepare('DELETE FROM food_items WHERE account_id = ? AND meal_id = ?').bind(ctx.accountId, meal.id),
    );
    ctx.statements.push(upsertMealStatement(ctx, meal));
    for (const [position, item] of meal.items.entries()) {
      ctx.statements.push(
        ctx.db
          .prepare(
            `INSERT INTO food_items
               (account_id, id, meal_id, name, calories, protein, carbs, fat, source, position)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT(account_id, id) DO UPDATE SET
               meal_id = excluded.meal_id,
               name = excluded.name,
               calories = excluded.calories,
               protein = excluded.protein,
               carbs = excluded.carbs,
               fat = excluded.fat,
               source = excluded.source,
               position = excluded.position`,
          )
          .bind(
            ctx.accountId,
            item.id,
            meal.id,
            item.name,
            item.calories,
            item.protein,
            item.carbs,
            item.fat,
            item.source ?? null,
            position,
          ),
      );
    }

    // 照片：manifest 之外的旧行连同 R2 对象一起清理（用户从 3 张改成 1 张）；
    // manifest 内、尚未 PUT 的旧行保留，客户端随后会上传覆盖。
    const manifestIndexes = new Set(meal.photos.map((photo) => photo.index));
    for (const row of ctx.state.photos.get(meal.id) ?? []) {
      if (manifestIndexes.has(row.idx)) continue;
      ctx.statements.push(
        ctx.db
          .prepare('DELETE FROM photos WHERE account_id = ? AND meal_id = ? AND idx = ?')
          .bind(ctx.accountId, meal.id, row.idx),
      );
      ctx.stalePhotoKeys.push(row.r2_key);
    }

    ctx.state.meals.set(meal.id, { clientUpdatedAt, deletedAt: null });
    ctx.counts.accepted.meals += 1;
  }
}

function planWeights(ctx: PlanContext, weights: WeightInput[]): void {
  for (const weight of weights) {
    const clientUpdatedAt = parseMs(weight.clientUpdatedAt);
    if (!shouldApply(ctx.state.weights.get(weight.id), clientUpdatedAt)) {
      ctx.counts.skipped += 1;
      continue;
    }

    ctx.statements.push(
      ctx.db
        .prepare(
          `INSERT INTO weights
             (account_id, id, occurred_at_ms, weight_kg, client_updated_at_ms, server_updated_at_ms, deleted_at_ms)
           VALUES (?, ?, ?, ?, ?, ?, NULL)
           ON CONFLICT(account_id, id) DO UPDATE SET
             occurred_at_ms = excluded.occurred_at_ms,
             weight_kg = excluded.weight_kg,
             client_updated_at_ms = excluded.client_updated_at_ms,
             server_updated_at_ms = excluded.server_updated_at_ms,
             deleted_at_ms = NULL`,
        )
        .bind(ctx.accountId, weight.id, parseMs(weight.occurredAt), weight.weightKg, clientUpdatedAt, ctx.now),
    );
    ctx.state.weights.set(weight.id, { clientUpdatedAt, deletedAt: null });
    ctx.counts.accepted.weights += 1;
  }
}

function planJournals(ctx: PlanContext, journals: JournalInput[]): void {
  const byDay = new Map<string, string>();
  for (const [id, state] of ctx.state.journals) {
    if (state.deletedAt === null) byDay.set(state.businessDay, id);
  }

  for (const journal of journals) {
    const clientUpdatedAt = parseMs(journal.clientUpdatedAt);
    const prior = ctx.state.journals.get(journal.id);
    const occupant = byDay.get(journal.businessDay);
    if (occupant && occupant !== journal.id) {
      ctx.counts.conflicts += 1;
      continue;
    }
    if (!shouldApply(prior, clientUpdatedAt)) {
      ctx.counts.skipped += 1;
      continue;
    }

    ctx.statements.push(
      ctx.db
        .prepare(
          `INSERT INTO journals
             (account_id, id, business_day, date_ms, text, client_updated_at_ms, server_updated_at_ms, deleted_at_ms)
           VALUES (?, ?, ?, ?, ?, ?, ?, NULL)
           ON CONFLICT(account_id, id) DO UPDATE SET
             business_day = excluded.business_day,
             date_ms = excluded.date_ms,
             text = excluded.text,
             client_updated_at_ms = excluded.client_updated_at_ms,
             server_updated_at_ms = excluded.server_updated_at_ms,
             deleted_at_ms = NULL`,
        )
        .bind(
          ctx.accountId,
          journal.id,
          journal.businessDay,
          parseMs(journal.date),
          journal.text,
          clientUpdatedAt,
          ctx.now,
        ),
    );

    if (prior && prior.deletedAt === null && prior.businessDay !== journal.businessDay) {
      byDay.delete(prior.businessDay);
    }
    byDay.set(journal.businessDay, journal.id);
    ctx.state.journals.set(journal.id, {
      businessDay: journal.businessDay,
      clientUpdatedAt,
      deletedAt: null,
    });
    ctx.counts.accepted.journals += 1;
  }
}

function planAdvices(ctx: PlanContext, advices: AdviceInput[]): void {
  const naturalKey = (businessDay: string, channel: string): string => `${businessDay}\u0000${channel}`;
  const byKey = new Map<string, string>();
  for (const [id, state] of ctx.state.advices) {
    if (state.deletedAt === null) byKey.set(naturalKey(state.businessDay, state.channel), id);
  }

  for (const advice of advices) {
    const clientUpdatedAt = parseMs(advice.clientUpdatedAt);
    const prior = ctx.state.advices.get(advice.id);
    const occupant = byKey.get(naturalKey(advice.businessDay, advice.channel));
    if (occupant && occupant !== advice.id) {
      ctx.counts.conflicts += 1;
      continue;
    }
    if (!shouldApply(prior, clientUpdatedAt)) {
      ctx.counts.skipped += 1;
      continue;
    }

    ctx.statements.push(
      ctx.db
        .prepare(
          `INSERT INTO advices
             (account_id, id, business_day, date_ms, content, generated_at_ms, model_tag, channel,
              client_updated_at_ms, server_updated_at_ms, deleted_at_ms)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
           ON CONFLICT(account_id, id) DO UPDATE SET
             business_day = excluded.business_day,
             date_ms = excluded.date_ms,
             content = excluded.content,
             generated_at_ms = excluded.generated_at_ms,
             model_tag = excluded.model_tag,
             channel = excluded.channel,
             client_updated_at_ms = excluded.client_updated_at_ms,
             server_updated_at_ms = excluded.server_updated_at_ms,
             deleted_at_ms = NULL`,
        )
        .bind(
          ctx.accountId,
          advice.id,
          advice.businessDay,
          parseMs(advice.date),
          advice.content,
          parseMs(advice.generatedAt),
          advice.modelTag,
          advice.channel,
          clientUpdatedAt,
          ctx.now,
        ),
    );

    if (prior && prior.deletedAt === null) {
      byKey.delete(naturalKey(prior.businessDay, prior.channel));
    }
    byKey.set(naturalKey(advice.businessDay, advice.channel), advice.id);
    ctx.state.advices.set(advice.id, {
      businessDay: advice.businessDay,
      channel: advice.channel,
      clientUpdatedAt,
      deletedAt: null,
    });
    ctx.counts.accepted.advices += 1;
  }
}

function upsertWorkoutStatement(
  ctx: PlanContext,
  workout: WorkoutInput,
  clientUpdatedAt: number,
): D1PreparedStatement {
  const startAt = parseMs(workout.startAt);
  return ctx.db
    .prepare(
      `INSERT INTO workouts
         (account_id, id, snapshot_date_ms, uuid, activity_type, duration_minutes, energy_kcal,
          start_at_ms, client_updated_at_ms, server_updated_at_ms, deleted_at_ms)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
       ON CONFLICT(account_id, id) DO UPDATE SET
         snapshot_date_ms = excluded.snapshot_date_ms,
         uuid = excluded.uuid,
         activity_type = excluded.activity_type,
         duration_minutes = excluded.duration_minutes,
         energy_kcal = excluded.energy_kcal,
         start_at_ms = excluded.start_at_ms,
         client_updated_at_ms = excluded.client_updated_at_ms,
         server_updated_at_ms = excluded.server_updated_at_ms,
         deleted_at_ms = NULL`,
    )
    .bind(
      ctx.accountId,
      workout.id,
      startOfUtcDayMs(startAt),
      workout.uuid,
      workout.activityType,
      workout.durationMinutes,
      workout.energyKcal ?? null,
      startAt,
      clientUpdatedAt,
      ctx.now,
    );
}

/** 写入一条运动；返回是否真正写入。快照内嵌运动不单独计数。 */
function applyWorkout(
  ctx: PlanContext,
  workout: WorkoutInput,
  clientUpdatedAt: number,
  countSkipped: boolean,
): boolean {
  if (!shouldApply(ctx.state.workouts.get(workout.id), clientUpdatedAt)) {
    if (countSkipped) ctx.counts.skipped += 1;
    return false;
  }
  ctx.statements.push(upsertWorkoutStatement(ctx, workout, clientUpdatedAt));
  ctx.state.workouts.set(workout.id, { clientUpdatedAt, deletedAt: null });
  return true;
}

function planWorkouts(ctx: PlanContext, workouts: WorkoutInput[]): void {
  for (const workout of workouts) {
    // WorkoutDTO 没有 clientUpdatedAt：用批次 sentAt 作为 LWW 时间。
    if (applyWorkout(ctx, workout, ctx.sentAtMs, true)) {
      ctx.counts.accepted.workouts += 1;
    }
  }
}

function planSnapshots(ctx: PlanContext, snapshots: HealthSnapshotInput[]): void {
  const byDate = new Map<number, string>();
  for (const [id, state] of ctx.state.snapshots) {
    if (state.deletedAt === null) byDate.set(state.dateMs, id);
  }

  for (const snapshot of snapshots) {
    const clientUpdatedAt = parseMs(snapshot.clientUpdatedAt);
    const dateMs = parseMs(snapshot.date);
    const prior = ctx.state.snapshots.get(snapshot.id);
    const occupant = byDate.get(dateMs);
    if (occupant && occupant !== snapshot.id) {
      ctx.counts.conflicts += 1;
      continue;
    }
    if (!shouldApply(prior, clientUpdatedAt)) {
      ctx.counts.skipped += 1;
      continue;
    }

    ctx.statements.push(
      ctx.db
        .prepare(
          `INSERT INTO health_snapshots
             (account_id, id, date_ms, healthkit_json, garmin_json, synced_at_ms,
              client_updated_at_ms, server_updated_at_ms, deleted_at_ms)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL)
           ON CONFLICT(account_id, id) DO UPDATE SET
             date_ms = excluded.date_ms,
             healthkit_json = excluded.healthkit_json,
             garmin_json = excluded.garmin_json,
             synced_at_ms = excluded.synced_at_ms,
             client_updated_at_ms = excluded.client_updated_at_ms,
             server_updated_at_ms = excluded.server_updated_at_ms,
             deleted_at_ms = NULL`,
        )
        .bind(
          ctx.accountId,
          snapshot.id,
          dateMs,
          toJsonText(snapshot.healthKit),
          toJsonText(snapshot.garmin),
          parseMs(snapshot.syncedAt),
          clientUpdatedAt,
          ctx.now,
        ),
    );

    if (prior && prior.deletedAt === null && prior.dateMs !== dateMs) {
      byDate.delete(prior.dateMs);
    }
    byDate.set(dateMs, snapshot.id);
    ctx.state.snapshots.set(snapshot.id, { dateMs, clientUpdatedAt, deletedAt: null });
    ctx.counts.accepted.healthSnapshots += 1;

    // 快照内嵌运动：与顶层 workouts 按 (account_id,id) 幂等；用快照的 clientUpdatedAt 做 LWW。
    // 快照本身被跳过（LWW/冲突）时其子运动也不写，避免旧快照覆盖新运动。
    for (const workout of snapshot.workouts) {
      applyWorkout(ctx, workout, clientUpdatedAt, false);
    }
  }
}

function deletionState(ctx: PlanContext, type: SyncDeletionEntityType): Map<string, EntityState> {
  switch (type) {
    case 'meal':
      return ctx.state.meals;
    case 'weight':
      return ctx.state.weights;
    case 'journal':
      return ctx.state.journals;
    case 'advice':
      return ctx.state.advices;
    case 'healthSnapshot':
      return ctx.state.snapshots;
    case 'workout':
      return ctx.state.workouts;
  }
}

const DELETION_TABLES: Record<SyncDeletionEntityType, string> = {
  meal: 'meals',
  weight: 'weights',
  journal: 'journals',
  advice: 'advices',
  healthSnapshot: 'health_snapshots',
  workout: 'workouts',
};

function planDeletions(ctx: PlanContext, deletions: DeletionInput[]): void {
  for (const deletion of deletions) {
    const state = deletionState(ctx, deletion.entityType).get(deletion.id);
    if (!state) {
      // 没有可删的服务器行：不造墓碑（schema 无 tombstones 表），由客户端重试兜底。
      ctx.counts.skipped += 1;
      continue;
    }

    const incoming = parseMs(deletion.clientUpdatedAt);
    if (incoming <= Math.max(state.clientUpdatedAt, state.deletedAt ?? 0)) {
      ctx.counts.skipped += 1;
      continue;
    }

    const deletedAt = Math.max(state.deletedAt ?? 0, incoming);
    ctx.statements.push(
      ctx.db
        .prepare(
          `UPDATE ${DELETION_TABLES[deletion.entityType]}
              SET deleted_at_ms = ?, server_updated_at_ms = ?
            WHERE account_id = ? AND id = ?`,
        )
        .bind(deletedAt, ctx.now, ctx.accountId, deletion.id),
    );
    state.deletedAt = deletedAt;
    ctx.counts.accepted.deletions += 1;

    if (deletion.entityType === 'meal') {
      ctx.statements.push(
        ctx.db.prepare('DELETE FROM food_items WHERE account_id = ? AND meal_id = ?').bind(ctx.accountId, deletion.id),
      );
      ctx.statements.push(
        ctx.db.prepare('DELETE FROM photos WHERE account_id = ? AND meal_id = ?').bind(ctx.accountId, deletion.id),
      );
      // 餐食被软删 → 它的照片 R2 对象也一并清理（提交成功后执行）。
      for (const row of ctx.state.photos.get(deletion.id) ?? []) {
        ctx.stalePhotoKeys.push(row.r2_key);
      }
    }
  }
}

async function loadCachedBatch(
  db: D1Database,
  accountId: string,
  batchId: string,
): Promise<SyncPushResult | null> {
  const row = await db
    .prepare('SELECT response_json FROM sync_batches WHERE account_id = ? AND batch_id = ?')
    .bind(accountId, batchId)
    .first<{ response_json: string }>();
  if (!row) return null;
  try {
    return JSON.parse(row.response_json) as SyncPushResult;
  } catch {
    throw APIError.internal('stored sync batch response is corrupt');
  }
}

function isUniqueViolation(error: unknown): boolean {
  const message = error instanceof Error ? error.message : String(error);
  return /UNIQUE constraint failed/i.test(message);
}

async function buildPlan(
  db: D1Database,
  accountId: string,
  input: SyncPushInput,
  now: number,
): Promise<{ statements: D1PreparedStatement[]; counts: PushCounts; stalePhotoKeys: string[] }> {
  const changes = input.changes;
  const workoutIds = union(
    changes.workouts.map((workout) => workout.id),
    changes.healthSnapshots.flatMap((snapshot) => snapshot.workouts.map((workout) => workout.id)),
  );
  const state = await loadSyncState(db, accountId, changes, workoutIds);
  const ctx: PlanContext = {
    db,
    accountId,
    now,
    sentAtMs: parseMs(input.sentAt),
    statements: [],
    counts: {
      accepted: {
        meals: 0,
        weights: 0,
        journals: 0,
        advices: 0,
        healthSnapshots: 0,
        workouts: 0,
        deletions: 0,
      },
      skipped: 0,
      conflicts: 0,
    },
    state,
    stalePhotoKeys: [],
  };

  planMeals(ctx, changes.meals);
  planWeights(ctx, changes.weights);
  planJournals(ctx, changes.journals);
  planAdvices(ctx, changes.advices);
  planWorkouts(ctx, changes.workouts);
  planSnapshots(ctx, changes.healthSnapshots);
  // 删除最后执行：同一批次里删除优先于 upsert（与 iOS outbox 的合并规则一致）。
  planDeletions(ctx, changes.deletions);

  return { statements: ctx.statements, counts: ctx.counts, stalePhotoKeys: ctx.stalePhotoKeys };
}

/** 提交成功后 best-effort 删除 R2 对象；失败只记条数，不影响已提交的元数据。 */
async function cleanupPhotoObjects(bucket: R2Bucket | undefined, keys: readonly string[]): Promise<void> {
  const unique = [...new Set(keys)];
  if (!bucket || unique.length === 0) return;
  const settled = await Promise.allSettled(unique.map((key) => bucket.delete(key)));
  const failed = settled.filter((result) => result.status === 'rejected').length;
  if (failed > 0) {
    console.warn(JSON.stringify({ level: 'warn', event: 'photo_object_cleanup_failed', failed }));
  }
}

export interface PushOptions {
  /** 服务端时间（默认 Date.now()）。 */
  now?: number;
  /** 提供时在 D1 提交后清理 manifest 之外/已删餐食的 R2 对象（best-effort）。 */
  photos?: R2Bucket;
}

/**
 * 应用一个 push 批次。
 *
 * 预查询用于 LWW/自然键判断，所有写入（含 `sync_batches`）放在一个 `db.batch()` 里保证原子。
 * 并发下自然键/批次主键可能触发 UNIQUE：先查是否已有同批次响应，否则重试一次重新预查询。
 */
export async function pushSyncChanges(
  db: D1Database,
  accountId: string,
  input: SyncPushInput,
  options: PushOptions = {},
): Promise<SyncPushResult> {
  const now = options.now ?? Date.now();
  const cached = await loadCachedBatch(db, accountId, input.batchId);
  if (cached) return cached;

  for (let attempt = 0; attempt < 2; attempt += 1) {
    const { statements, counts, stalePhotoKeys } = await buildPlan(db, accountId, input, now);
    const result: SyncPushResult = {
      batchId: input.batchId,
      accepted: counts.accepted,
      skipped: counts.skipped,
      conflicts: counts.conflicts,
      serverTime: toIsoSeconds(now),
    };

    statements.push(
      db
        .prepare(
          `INSERT INTO sync_batches (account_id, batch_id, received_at_ms, response_json)
           VALUES (?, ?, ?, ?)`,
        )
        .bind(accountId, input.batchId, now, JSON.stringify(result)),
    );

    try {
      await db.batch(statements);
      await cleanupPhotoObjects(options.photos, stalePhotoKeys);
      return result;
    } catch (error) {
      const after = await loadCachedBatch(db, accountId, input.batchId);
      if (after) return after;
      if (attempt === 0 && isUniqueViolation(error)) continue;
      throw error;
    }
  }

  throw APIError.internal('failed to persist sync batch');
}
