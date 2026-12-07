-- 0001_init.sql
-- FoodJournal 云端 D1 schema（Sprint 2A）
-- 基准：docs/下一阶段工作计划.md §5.2。不要自行删表/改字段名。
-- 约定：时间统一 epoch ms（INTEGER）；business_day 用 YYYY-MM-DD；
--       所有业务表带 account_id，Worker 强制按鉴权账户过滤。

-- 账户：匿名阶段 type=anonymous；未来绑定后升级为 user
CREATE TABLE accounts (
  id TEXT PRIMARY KEY,
  type TEXT NOT NULL CHECK (type IN ('anonymous','user')),
  created_at_ms INTEGER NOT NULL,
  updated_at_ms INTEGER NOT NULL,
  deleted_at_ms INTEGER
);

-- 设备：App 同步用；token 只存哈希
CREATE TABLE devices (
  id TEXT PRIMARY KEY,
  account_id TEXT NOT NULL,
  name TEXT,
  platform TEXT,
  app_version TEXT,
  token_hash TEXT NOT NULL UNIQUE,
  token_prefix TEXT NOT NULL,
  scopes TEXT NOT NULL,
  recovery_code_hash TEXT,
  created_at_ms INTEGER NOT NULL,
  last_seen_at_ms INTEGER,
  revoked_at_ms INTEGER
);
CREATE INDEX idx_devices_account ON devices(account_id);

-- 外部只读 key
CREATE TABLE api_clients (
  id TEXT PRIMARY KEY,
  account_id TEXT NOT NULL,
  name TEXT NOT NULL,
  token_hash TEXT NOT NULL UNIQUE,
  token_prefix TEXT NOT NULL,
  scopes TEXT NOT NULL,
  created_at_ms INTEGER NOT NULL,
  last_used_at_ms INTEGER,
  revoked_at_ms INTEGER
);
CREATE INDEX idx_clients_account ON api_clients(account_id);

-- 未来用户绑定
CREATE TABLE auth_identities (
  id TEXT PRIMARY KEY,
  account_id TEXT NOT NULL,
  provider TEXT NOT NULL,
  subject TEXT NOT NULL,
  email TEXT,
  created_at_ms INTEGER NOT NULL,
  UNIQUE (provider, subject)
);

CREATE TABLE meals (
  account_id TEXT NOT NULL,
  id TEXT NOT NULL,
  occurred_at_ms INTEGER NOT NULL,
  business_day TEXT NOT NULL,
  meal_type TEXT NOT NULL,
  name TEXT NOT NULL,
  client_updated_at_ms INTEGER NOT NULL,
  server_updated_at_ms INTEGER NOT NULL,
  deleted_at_ms INTEGER,
  PRIMARY KEY (account_id, id)
);
CREATE INDEX idx_meals_account_day ON meals(account_id, business_day);

CREATE TABLE food_items (
  account_id TEXT NOT NULL,
  id TEXT NOT NULL,
  meal_id TEXT NOT NULL,
  name TEXT NOT NULL,
  calories REAL NOT NULL,
  protein REAL NOT NULL,
  carbs REAL NOT NULL,
  fat REAL NOT NULL,
  source TEXT,
  position INTEGER NOT NULL,
  PRIMARY KEY (account_id, id)
);
CREATE INDEX idx_food_items_meal ON food_items(account_id, meal_id);

CREATE TABLE photos (
  account_id TEXT NOT NULL,
  meal_id TEXT NOT NULL,
  idx INTEGER NOT NULL,
  r2_key TEXT NOT NULL,
  content_type TEXT NOT NULL,
  size_bytes INTEGER NOT NULL,
  sha256 TEXT NOT NULL,
  created_at_ms INTEGER NOT NULL,
  PRIMARY KEY (account_id, meal_id, idx)
);

CREATE TABLE weights (
  account_id TEXT NOT NULL,
  id TEXT NOT NULL,
  occurred_at_ms INTEGER NOT NULL,
  weight_kg REAL NOT NULL,
  client_updated_at_ms INTEGER NOT NULL,
  server_updated_at_ms INTEGER NOT NULL,
  deleted_at_ms INTEGER,
  PRIMARY KEY (account_id, id)
);
CREATE INDEX idx_weights_account_time ON weights(account_id, occurred_at_ms);

CREATE TABLE journals (
  account_id TEXT NOT NULL,
  id TEXT NOT NULL,
  business_day TEXT NOT NULL,
  date_ms INTEGER NOT NULL,
  text TEXT NOT NULL,
  client_updated_at_ms INTEGER NOT NULL,
  server_updated_at_ms INTEGER NOT NULL,
  deleted_at_ms INTEGER,
  PRIMARY KEY (account_id, id)
);
CREATE INDEX idx_journals_account_day ON journals(account_id, business_day);
CREATE UNIQUE INDEX idx_journals_unique_day
  ON journals(account_id, business_day) WHERE deleted_at_ms IS NULL;

CREATE TABLE advices (
  account_id TEXT NOT NULL,
  id TEXT NOT NULL,
  business_day TEXT NOT NULL,
  date_ms INTEGER NOT NULL,
  content TEXT NOT NULL,
  generated_at_ms INTEGER NOT NULL,
  model_tag TEXT NOT NULL,
  channel TEXT NOT NULL,
  client_updated_at_ms INTEGER NOT NULL,
  server_updated_at_ms INTEGER NOT NULL,
  deleted_at_ms INTEGER,
  PRIMARY KEY (account_id, id)
);
CREATE INDEX idx_advices_account_day ON advices(account_id, business_day, channel);
CREATE UNIQUE INDEX idx_advices_unique_day_channel
  ON advices(account_id, business_day, channel) WHERE deleted_at_ms IS NULL;

CREATE TABLE health_snapshots (
  account_id TEXT NOT NULL,
  id TEXT NOT NULL,
  date_ms INTEGER NOT NULL,
  healthkit_json TEXT,
  garmin_json TEXT,
  synced_at_ms INTEGER NOT NULL,
  client_updated_at_ms INTEGER NOT NULL,
  server_updated_at_ms INTEGER NOT NULL,
  deleted_at_ms INTEGER,
  PRIMARY KEY (account_id, id)
);
CREATE INDEX idx_snapshots_account_date ON health_snapshots(account_id, date_ms);
CREATE UNIQUE INDEX idx_snapshots_unique_date
  ON health_snapshots(account_id, date_ms) WHERE deleted_at_ms IS NULL;

CREATE TABLE workouts (
  account_id TEXT NOT NULL,
  id TEXT NOT NULL,
  snapshot_date_ms INTEGER NOT NULL,
  uuid TEXT NOT NULL,
  activity_type TEXT NOT NULL,
  duration_minutes REAL NOT NULL,
  energy_kcal REAL,
  start_at_ms INTEGER NOT NULL,
  client_updated_at_ms INTEGER NOT NULL,
  server_updated_at_ms INTEGER NOT NULL,
  deleted_at_ms INTEGER,
  PRIMARY KEY (account_id, id)
);
CREATE INDEX idx_workouts_account_time ON workouts(account_id, start_at_ms);

-- 幂等批次：同一 batchId 重试返回同一结果（Sprint 2B 使用）
CREATE TABLE sync_batches (
  account_id TEXT NOT NULL,
  batch_id TEXT NOT NULL,
  received_at_ms INTEGER NOT NULL,
  response_json TEXT NOT NULL,
  PRIMARY KEY (account_id, batch_id)
);
