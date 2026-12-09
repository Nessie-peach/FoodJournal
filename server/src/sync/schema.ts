/**
 * `POST /v1/sync/push` 请求契约（与 iOS `SyncPushRequest` / `SyncChanges` 一致）。
 *
 * - 未知字段被忽略（Zod 默认 strip）：body 里的 `accountId` 永远不会被采纳。
 * - `healthKit` / `garmin` 用 `.loose()` 保留未来字段，原样存 JSON。
 * - 图片只校验摘要形状，二进制与 `photos` 表由 Sprint 2B2 处理。
 */
import { z } from 'zod';
import { isBusinessDay } from '../read/query';

/** 当前支持的契约版本。 */
export const SYNC_SCHEMA_VERSION = 1;

/** 删除墓碑允许的实体类型（与 iOS `CloudEntityType.rawValue` 一致）。 */
export const SYNC_DELETION_ENTITY_TYPES = [
  'meal',
  'weight',
  'journal',
  'advice',
  'healthSnapshot',
  'workout',
] as const;

export type SyncDeletionEntityType = (typeof SYNC_DELETION_ENTITY_TYPES)[number];

/** ISO8601（必须带时区；接受 `Z` 或 `+08:00`，可选毫秒）。 */
const ISO_DATE_TIME = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})$/;

function isIsoDateTime(value: string): boolean {
  return ISO_DATE_TIME.test(value) && !Number.isNaN(Date.parse(value));
}

const isoDateTime = z
  .string()
  .max(64)
  .refine(isIsoDateTime, { message: 'must be an ISO8601 datetime with timezone' });

/** `YYYY-MM-DD`，且必须是真实存在的日历日；与读取侧 `isBusinessDay` 共用同一实现。 */
const businessDay = z
  .string()
  .regex(/^\d{4}-\d{2}-\d{2}$/, 'must be YYYY-MM-DD')
  .refine(isBusinessDay, { message: 'must be a real calendar date' });

const entityId = z.string().min(1).max(128);
const shortLabel = z.string().min(1).max(100);
const longText = z.string().max(1_000_000);
const optionalNumber = z.number().nullable().optional();

const foodItemSchema = z.object({
  id: entityId,
  name: z.string().min(1).max(200),
  calories: z.number().min(0).max(100_000),
  protein: z.number().min(0).max(100_000),
  carbs: z.number().min(0).max(100_000),
  fat: z.number().min(0).max(100_000),
  source: z.string().max(40).nullable().optional(),
});

const photoSchema = z.object({
  index: z.number().int().min(0).max(1_000),
  contentType: z.string().min(1).max(100),
  sizeBytes: z.number().int().min(0).max(100 * 1024 * 1024),
  // iOS 在未计算摘要时发送空字符串。
  sha256: z.string().max(128).default(''),
});

const mealSchema = z
  .object({
    id: entityId,
    occurredAt: isoDateTime,
    businessDay,
    mealType: shortLabel,
    name: z.string().min(1).max(500),
    items: z.array(foodItemSchema).max(100).default([]),
    photos: z.array(photoSchema).max(20).default([]),
    clientUpdatedAt: isoDateTime,
  })
  .superRefine((meal, ctx) => {
    const itemIds = new Set<string>();
    for (const [index, item] of meal.items.entries()) {
      if (itemIds.has(item.id)) {
        ctx.addIssue({ code: 'custom', path: ['items', index, 'id'], message: 'duplicate food item id' });
      }
      itemIds.add(item.id);
    }
    const photoIndexes = new Set<number>();
    for (const [index, photo] of meal.photos.entries()) {
      if (photoIndexes.has(photo.index)) {
        ctx.addIssue({ code: 'custom', path: ['photos', index, 'index'], message: 'duplicate photo index' });
      }
      photoIndexes.add(photo.index);
    }
  });

const weightSchema = z.object({
  id: entityId,
  occurredAt: isoDateTime,
  weightKg: z.number().min(0).max(2_000),
  clientUpdatedAt: isoDateTime,
});

const journalSchema = z.object({
  id: entityId,
  businessDay,
  date: isoDateTime,
  text: longText,
  clientUpdatedAt: isoDateTime,
});

const adviceSchema = z.object({
  id: entityId,
  businessDay,
  date: isoDateTime,
  content: longText,
  generatedAt: isoDateTime,
  modelTag: z.string().max(100),
  channel: shortLabel,
  clientUpdatedAt: isoDateTime,
});

const healthKitSchema = z
  .object({
    activeKcal: optionalNumber,
    restingKcal: optionalNumber,
    sleepMinutes: optionalNumber,
    sleepStart: isoDateTime.nullable().optional(),
    sleepEnd: isoDateTime.nullable().optional(),
    avgHR: optionalNumber,
    hrvMS: optionalNumber,
    hrvSource: z.string().max(40).nullable().optional(),
  })
  .loose();

const garminSchema = z
  .object({
    hrvLastNightAvg: optionalNumber,
    hrvWeeklyAvg: optionalNumber,
    hrvBaselineLow: optionalNumber,
    hrvBaselineHigh: optionalNumber,
    hrvMetric: z.string().max(20).optional(),
    bodyBatteryCurrent: optionalNumber,
    stressAvg: optionalNumber,
    deepSleepMin: optionalNumber,
    remSleepMin: optionalNumber,
    sleepScore: optionalNumber,
    steps: optionalNumber,
    activeKcal: optionalNumber,
    restingKcal: optionalNumber,
    sleepTotalMin: optionalNumber,
    lightSleepMin: optionalNumber,
    avgSleepStress: optionalNumber,
    stressMax: optionalNumber,
    bodyBatteryCharged: optionalNumber,
    bodyBatteryDrained: optionalNumber,
    hrvStatus: z.string().max(40).nullable().optional(),
    restingHeartRate: optionalNumber,
  })
  .loose();

const workoutSchema = z.object({
  id: entityId,
  uuid: entityId,
  activityType: shortLabel,
  durationMinutes: z.number().min(0).max(100_000),
  energyKcal: z.number().min(0).max(100_000).nullable().optional(),
  startAt: isoDateTime,
});

const healthSnapshotSchema = z.object({
  id: entityId,
  date: isoDateTime,
  healthKit: healthKitSchema.nullable().optional(),
  garmin: garminSchema.nullable().optional(),
  workouts: z.array(workoutSchema).max(200).default([]),
  syncedAt: isoDateTime,
  clientUpdatedAt: isoDateTime,
});

const deletionSchema = z.object({
  entityType: z.enum(SYNC_DELETION_ENTITY_TYPES),
  id: entityId,
  clientUpdatedAt: isoDateTime,
});

export const syncChangesSchema = z.object({
  meals: z.array(mealSchema).default([]),
  weights: z.array(weightSchema).default([]),
  journals: z.array(journalSchema).default([]),
  advices: z.array(adviceSchema).default([]),
  healthSnapshots: z.array(healthSnapshotSchema).default([]),
  workouts: z.array(workoutSchema).default([]),
  deletions: z.array(deletionSchema).default([]),
});

export const syncPushSchema = z.object({
  batchId: entityId,
  sentAt: isoDateTime,
  schemaVersion: z.number().int(),
  changes: syncChangesSchema,
});

export type SyncPushInput = z.infer<typeof syncPushSchema>;
export type SyncChangesInput = SyncPushInput['changes'];
export type MealInput = SyncChangesInput['meals'][number];
export type WeightInput = SyncChangesInput['weights'][number];
export type JournalInput = SyncChangesInput['journals'][number];
export type AdviceInput = SyncChangesInput['advices'][number];
export type HealthSnapshotInput = SyncChangesInput['healthSnapshots'][number];
export type WorkoutInput = SyncChangesInput['workouts'][number];
export type DeletionInput = SyncChangesInput['deletions'][number];

/** 批次总条数（与 iOS `SyncChanges.totalCount` 口径一致，不含内嵌 items/photos）。 */
export function countSyncChanges(changes: SyncChangesInput): number {
  return (
    changes.meals.length +
    changes.weights.length +
    changes.journals.length +
    changes.advices.length +
    changes.healthSnapshots.length +
    changes.workouts.length +
    changes.deletions.length
  );
}
