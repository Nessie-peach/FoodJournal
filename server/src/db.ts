/** D1 行类型与账户作用域查询。所有业务查询都带 account_id（来自鉴权上下文，不接受客户端输入）。 */

export interface AccountRow {
  id: string;
  type: 'anonymous' | 'user';
  created_at_ms: number;
  updated_at_ms: number;
  deleted_at_ms: number | null;
}

export interface DeviceRow {
  id: string;
  account_id: string;
  name: string | null;
  platform: string | null;
  app_version: string | null;
  token_hash: string;
  token_prefix: string;
  scopes: string;
  recovery_code_hash: string | null;
  created_at_ms: number;
  last_seen_at_ms: number | null;
  revoked_at_ms: number | null;
}

export interface ClientRow {
  id: string;
  account_id: string;
  name: string;
  token_hash: string;
  token_prefix: string;
  scopes: string;
  created_at_ms: number;
  last_used_at_ms: number | null;
  revoked_at_ms: number | null;
}

/** `photos` 行：一张照片的元数据（二进制在 R2，key 由账户/餐食/index/sha256 组成）。 */
export interface PhotoRow {
  account_id: string;
  meal_id: string;
  idx: number;
  r2_key: string;
  content_type: string;
  size_bytes: number;
  sha256: string;
  created_at_ms: number;
}

/** scopes 在 D1 里是 JSON 数组文本。损坏时返回空数组（宁可少权限）。 */
export function parseScopes(raw: string): string[] {
  try {
    const parsed: unknown = JSON.parse(raw);
    if (!Array.isArray(parsed)) return [];
    return parsed.filter((scope): scope is string => typeof scope === 'string');
  } catch {
    return [];
  }
}

export async function insertAnonymousAccountWithDevice(
  db: D1Database,
  input: {
    accountId: string;
    deviceId: string;
    tokenHash: string;
    tokenPrefix: string;
    scopes: readonly string[];
    name: string | null;
    platform: string | null;
    appVersion: string | null;
    nowMs: number;
  },
): Promise<void> {
  await db.batch([
    db
      .prepare('INSERT INTO accounts (id, type, created_at_ms, updated_at_ms, deleted_at_ms) VALUES (?, ?, ?, ?, NULL)')
      .bind(input.accountId, 'anonymous', input.nowMs, input.nowMs),
    db
      .prepare(
        `INSERT INTO devices
           (id, account_id, name, platform, app_version, token_hash, token_prefix, scopes,
            recovery_code_hash, created_at_ms, last_seen_at_ms, revoked_at_ms)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, NULL, NULL)`,
      )
      .bind(
        input.deviceId,
        input.accountId,
        input.name,
        input.platform,
        input.appVersion,
        input.tokenHash,
        input.tokenPrefix,
        JSON.stringify([...input.scopes]),
        input.nowMs,
      ),
  ]);
}

export async function getAccount(db: D1Database, accountId: string): Promise<AccountRow | null> {
  return db.prepare('SELECT * FROM accounts WHERE id = ? AND deleted_at_ms IS NULL').bind(accountId).first<AccountRow>();
}

export async function getDeviceByTokenHash(db: D1Database, tokenHash: string): Promise<DeviceRow | null> {
  return db.prepare('SELECT * FROM devices WHERE token_hash = ?').bind(tokenHash).first<DeviceRow>();
}

export async function getDeviceById(db: D1Database, accountId: string, deviceId: string): Promise<DeviceRow | null> {
  return db
    .prepare('SELECT * FROM devices WHERE account_id = ? AND id = ?')
    .bind(accountId, deviceId)
    .first<DeviceRow>();
}

export async function getClientByTokenHash(db: D1Database, tokenHash: string): Promise<ClientRow | null> {
  return db.prepare('SELECT * FROM api_clients WHERE token_hash = ?').bind(tokenHash).first<ClientRow>();
}

export async function getClientById(db: D1Database, accountId: string, clientId: string): Promise<ClientRow | null> {
  return db
    .prepare('SELECT * FROM api_clients WHERE account_id = ? AND id = ?')
    .bind(accountId, clientId)
    .first<ClientRow>();
}

export async function rotateDeviceToken(
  db: D1Database,
  deviceId: string,
  tokenHash: string,
  tokenPrefix: string,
  nowMs: number,
): Promise<number> {
  const result = await db
    .prepare('UPDATE devices SET token_hash = ?, token_prefix = ?, last_seen_at_ms = ? WHERE id = ? AND revoked_at_ms IS NULL')
    .bind(tokenHash, tokenPrefix, nowMs, deviceId)
    .run();
  return result.meta.changes ?? 0;
}

export async function revokeDevice(db: D1Database, accountId: string, deviceId: string, nowMs: number): Promise<number> {
  const result = await db
    .prepare('UPDATE devices SET revoked_at_ms = ? WHERE account_id = ? AND id = ? AND revoked_at_ms IS NULL')
    .bind(nowMs, accountId, deviceId)
    .run();
  return result.meta.changes ?? 0;
}

export async function insertClient(
  db: D1Database,
  input: {
    clientId: string;
    accountId: string;
    name: string;
    tokenHash: string;
    tokenPrefix: string;
    scopes: readonly string[];
    nowMs: number;
  },
): Promise<void> {
  await db
    .prepare(
      `INSERT INTO api_clients
         (id, account_id, name, token_hash, token_prefix, scopes, created_at_ms, last_used_at_ms, revoked_at_ms)
       VALUES (?, ?, ?, ?, ?, ?, ?, NULL, NULL)`,
    )
    .bind(
      input.clientId,
      input.accountId,
      input.name,
      input.tokenHash,
      input.tokenPrefix,
      JSON.stringify([...input.scopes]),
      input.nowMs,
    )
    .run();
}

export async function listClients(
  db: D1Database,
  accountId: string,
  includeRevoked: boolean,
): Promise<ClientRow[]> {
  const sql = includeRevoked
    ? 'SELECT * FROM api_clients WHERE account_id = ? ORDER BY created_at_ms DESC'
    : 'SELECT * FROM api_clients WHERE account_id = ? AND revoked_at_ms IS NULL ORDER BY created_at_ms DESC';
  const { results } = await db.prepare(sql).bind(accountId).all<ClientRow>();
  return results ?? [];
}

/** 仅撤销本账户的 client；其他账户的 id 一律按不存在处理（不泄露存在性）。 */
export async function revokeClient(
  db: D1Database,
  accountId: string,
  clientId: string,
  nowMs: number,
): Promise<ClientRow | null> {
  const existing = await getClientById(db, accountId, clientId);
  if (!existing) return null;
  if (existing.revoked_at_ms !== null) return existing;
  await db
    .prepare('UPDATE api_clients SET revoked_at_ms = ? WHERE account_id = ? AND id = ? AND revoked_at_ms IS NULL')
    .bind(nowMs, accountId, clientId)
    .run();
  return { ...existing, revoked_at_ms: nowMs };
}

export async function touchDeviceLastSeen(db: D1Database, deviceId: string, nowMs: number): Promise<void> {
  await db.prepare('UPDATE devices SET last_seen_at_ms = ? WHERE id = ?').bind(nowMs, deviceId).run();
}

export async function touchClientLastUsed(db: D1Database, clientId: string, nowMs: number): Promise<void> {
  await db.prepare('UPDATE api_clients SET last_used_at_ms = ? WHERE id = ?').bind(nowMs, clientId).run();
}

/* ------------------------------------------------------------------ *
 * photos（照片元数据）：二进制在 R2，这里只存 key/类型/大小/摘要
 * ------------------------------------------------------------------ */

const IN_CHUNK = 90;

function placeholders(count: number): string {
  return new Array(count).fill('?').join(', ');
}

/** 账户内未软删的餐食 id；跨账户与已删除一律返回 null（调用方转成 404）。 */
export async function getLiveMealId(db: D1Database, accountId: string, mealId: string): Promise<string | null> {
  const row = await db
    .prepare('SELECT id FROM meals WHERE account_id = ? AND id = ? AND deleted_at_ms IS NULL')
    .bind(accountId, mealId)
    .first<{ id: string }>();
  return row?.id ?? null;
}

export async function getPhotoRow(
  db: D1Database,
  accountId: string,
  mealId: string,
  index: number,
): Promise<PhotoRow | null> {
  return db
    .prepare('SELECT * FROM photos WHERE account_id = ? AND meal_id = ? AND idx = ?')
    .bind(accountId, mealId, index)
    .first<PhotoRow>();
}

/** 批量取某账户多个餐食的照片行（push 少图清理用）；ids 为空时不查库。 */
export async function listPhotoRows(
  db: D1Database,
  accountId: string,
  mealIds: readonly string[],
): Promise<PhotoRow[]> {
  const ids = [...new Set(mealIds)];
  if (ids.length === 0) return [];
  const rows: PhotoRow[] = [];
  for (let index = 0; index < ids.length; index += IN_CHUNK) {
    const group = ids.slice(index, index + IN_CHUNK);
    const { results } = await db
      .prepare(`SELECT * FROM photos WHERE account_id = ? AND meal_id IN (${placeholders(group.length)})`)
      .bind(accountId, ...group)
      .all<PhotoRow>();
    rows.push(...(results ?? []));
  }
  return rows;
}

/** 按 `(account_id, meal_id, idx)` 覆盖写一行。 */
export async function upsertPhotoRow(
  db: D1Database,
  input: {
    accountId: string;
    mealId: string;
    index: number;
    r2Key: string;
    contentType: string;
    sizeBytes: number;
    sha256: string;
    nowMs: number;
  },
): Promise<void> {
  await db
    .prepare(
      `INSERT INTO photos (account_id, meal_id, idx, r2_key, content_type, size_bytes, sha256, created_at_ms)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT(account_id, meal_id, idx) DO UPDATE SET
         r2_key = excluded.r2_key,
         content_type = excluded.content_type,
         size_bytes = excluded.size_bytes,
         sha256 = excluded.sha256,
         created_at_ms = excluded.created_at_ms`,
    )
    .bind(
      input.accountId,
      input.mealId,
      input.index,
      input.r2Key,
      input.contentType,
      input.sizeBytes,
      input.sha256,
      input.nowMs,
    )
    .run();
}

/** 删除一行；返回受影响行数（0 表示本来就没有，删除幂等）。 */
export async function deletePhotoRow(
  db: D1Database,
  accountId: string,
  mealId: string,
  index: number,
): Promise<number> {
  const result = await db
    .prepare('DELETE FROM photos WHERE account_id = ? AND meal_id = ? AND idx = ?')
    .bind(accountId, mealId, index)
    .run();
  return result.meta.changes ?? 0;
}
