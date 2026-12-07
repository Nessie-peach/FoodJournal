# FoodJournal Cloud API（Cloudflare Worker）

TypeScript + Hono + Zod + D1，测试用 Vitest + `@cloudflare/vitest-plugin`
（在 Workers 运行时 / Miniflare 里跑，真实 D1）。

已实现：匿名设备身份（Sprint 2A）、`POST /v1/sync/push` 元数据上传（Sprint 2B1）、
餐食照片二进制 `PUT/GET/DELETE /v1/meals/{id}/photos/{index}`（Sprint 2B2A）、
只读列表/详情 + `GET /v1/export` 全量导出 + `DELETE /v1/account` 账户删除（Sprint 2B2B）。
账户 claim/recovery、Web 管理后台、CORS、`/v1/stats` 聚合仍未实现（后续 Sprint）。

## 环境要求

- Node 20+（本机验证用 Node 22.23.4）。本机没有系统 Node 时用下载好的二进制：
  ```bash
  export NODE_HOME="$TMPDIR/node/node-v22.23.4-darwin-arm64"
  export PATH="$NODE_HOME/bin:$PATH"
  node -v   # v22.23.4
  ```
- 本地开发/迁移不需要 `wrangler login`，全部用 `--local`；远程部署与迁移见「远程环境（staging / production）」。

## 本地开发

```bash
cd server
npm install
cp .dev.vars.example .dev.vars     # 只放本地占位值；.dev.vars 已 gitignore
npx wrangler d1 migrations apply DB --local
npm run dev                         # http://127.0.0.1:8787
curl -s http://127.0.0.1:8787/v1/health
```

本地 D1 与 R2 状态在 `server/.wrangler/`（已 gitignore），删掉即重置。

## 远程环境（staging / production）

| 环境 | Worker | D1 | R2 | Secret 命令 |
|---|---|---|---|---|
| staging | `foodjournal-api-staging` | `foodjournal-db-staging` | `foodjournal-photos-staging` | 加 `--env staging` |
| production | `foodjournal-api` | `foodjournal-db-production` | `foodjournal-photos-production` | 加 `--env production` |

```bash
cd server
npx wrangler login                  # 一次性浏览器授权；只有远程操作需要

# staging
npm run db:migrate:staging
npm run deploy:staging
npx wrangler secret put REGISTRATION_TOKEN --env staging
npx wrangler secret put API_KEY_PEPPER --env staging

# production（staging 验收通过后）
npm run db:migrate:production
npm run deploy:production
npx wrangler secret put REGISTRATION_TOKEN --env production
npx wrangler secret put API_KEY_PEPPER --env production
```

**禁止事项**

- 不要直接 `wrangler deploy` / `npm run deploy`：顶层 `wrangler.toml` 是本地占位配置，`database_id` 不是真实库。
- 不要混用环境：staging 与 production 的 D1/R2 独立，secret 也各自独立。
- 不要把 secret 值写进 `wrangler.toml`、README、脚本或聊天；只用 `wrangler secret put` 交互输入。
- 不要把 `.dev.vars`、`.wrangler/` 提交 git；R2 桶保持私有，不配置公开访问。

### 环境变量 / Secret

| 名称 | 来源 | 说明 |
|---|---|---|
| `DB` | `wrangler.toml` 绑定 | D1 数据库 |
| `PHOTOS` | `wrangler.toml` 绑定 | R2 私有桶（照片二进制，Sprint 2B2A 起使用） |
| `REGISTRATION_TOKEN` | 本地 `.dev.vars` / 生产 Secret | 注册设备时用 `X-Registration-Token` 提供 |
| `API_KEY_PEPPER` | 本地 `.dev.vars` / 生产 Secret | 设备/client key 的 HMAC pepper；轮换会让所有旧 key 失效 |
| `ENVIRONMENT` | `wrangler.toml [vars]` | 运行环境标识 |
| `MAX_BATCH_RECORDS` / `MAX_PAYLOAD_BYTES` | `wrangler.toml [vars]` | push 批次条数（默认 100）与请求体字节上限（默认 5MB） |
| `MAX_PHOTO_BYTES` | `wrangler.toml [vars]` | 单张照片字节上限（默认 5MB） |

**不要**把真实 `REGISTRATION_TOKEN` / `API_KEY_PEPPER` / 设备 key 写进仓库、README、日志或聊天。
生产用 `npx wrangler secret put <NAME>`（由本人执行，不在本 Sprint 范围）。

## 测试

```bash
cd server
npm test          # vitest run（当前 169 tests / 0 failures）
npm run typecheck # tsc --noEmit
```

- 测试通过 `cloudflare:test` 的 `SELF.fetch()` 走真实 Worker 入口，D1 为 Miniflare 本地实例。
- `test/setup.ts` 用 `0001_init.sql` 建表，并在每个用例前清空业务表与限流状态。
- `test/sync.test.ts` 覆盖 push 的鉴权/幂等/LWW/子行替换/自然键/软删除/账户隔离/批次限制。
- `test/photos.test.ts` 覆盖照片的鉴权/scope、index/类型/大小/摘要校验、账户隔离、幂等上传、
  同 index 替换清理旧 R2、删除清理 R2、push manifest 少图清理（R2 断言用 Miniflare 的 `env.PHOTOS`）。
- `test/read.test.ts` 覆盖 6 个读取端点的 scope（设备 `read:self` / client 各 `read:*`）、
  排序与字段、照片元数据与相对 URL、详情 404 不泄露存在性、游标分页与非法参数、
  业务日/时间/`channel` 过滤、健康快照 JSON 损坏降级、运动归属、账户隔离。
- `test/export.test.ts` 覆盖导出 scope（client 需全部读 scope）、不含凭据/`account_id`/R2 key/照片二进制、
  `includeDeleted` 墓碑语义与 `includePhotos` 参数校验。
- `test/account.test.ts` 覆盖账户删除的 scope、D1 全清、R2 清空、旧设备/client key 立即 401、
  跨账户不可删、重复删除 401。
- 不打印/断言完整 key；断言只看前缀与哈希。

## 端点

| 方法 | 路径 | 鉴权 | 说明 |
|---|---|---|---|
| GET | `/v1/health` | 无 | `status` / `schemaVersion` / `serverTime` / `minAppVersion` |
| POST | `/v1/devices/register` | `X-Registration-Token` | 创建匿名账户 + 设备，仅返回一次 `apiKey` |
| POST | `/v1/devices/rotate` | 设备 key | 换新 key，旧 key 立即失效 |
| POST | `/v1/devices/revoke` | 设备 key | 撤销当前设备 |
| GET | `/v1/me` | 设备 / client key | 账户类型、主体前缀、scope |
| POST | `/v1/clients` | 设备 key + `clients:manage` | 创建只读 `fjread_` key |
| GET | `/v1/clients` | 设备 key + `clients:manage` | 列出 client（只显示前缀），`?includeRevoked=true` 可含已撤销 |
| DELETE | `/v1/clients/{id}` | 设备 key + `clients:manage` | 撤销 client |
| POST | `/v1/sync/push` | 设备 key + `sync:write` | 元数据上传：幂等批次、LWW、自然键、软删除 |
| PUT | `/v1/meals/{id}/photos/{index}` | 设备 key + `sync:write` | 上传/替换照片（JPEG/PNG，≤5MB）到私有 R2 |
| GET | `/v1/meals/{id}/photos/{index}` | 设备 key（`read:self`/`read:photos`）或 client key（`read:photos`） | 返回照片原始字节 |
| DELETE | `/v1/meals/{id}/photos/{index}` | 设备 key + `sync:write` | 删除照片（D1 行 + R2 对象），204 |
| GET | `/v1/meals` | 设备 `read:self` / client `read:meals` | 餐食列表（items + photos 元数据，游标分页） |
| GET | `/v1/meals/{id}` | 设备 `read:self` / client `read:meals` | 餐食详情；不存在/跨账户/已删除一律 404 |
| GET | `/v1/weights` | 设备 `read:self` / client `read:health` | 体重列表（`from`/`to` 过滤） |
| GET | `/v1/journals` | 设备 `read:self` / client `read:journal` | 小记列表（业务日过滤） |
| GET | `/v1/advices` | 设备 `read:self` / client `read:advice` | 建议列表（业务日 + `channel`） |
| GET | `/v1/health-snapshots` | 设备 `read:self` / client `read:health` | 健康快照（含同日 workouts） |
| GET | `/v1/workouts` | 设备 `read:self` / client `read:health` | 运动列表（`from`/`to` 过滤） |
| GET | `/v1/export` | 设备 `read:self` / client 全部 `read:*` | 全量导出（不含照片二进制/凭据） |
| DELETE | `/v1/account` | 设备 key + `account:delete` | 硬删账户：D1 行 + R2 对象 |

### POST /v1/sync/push（Sprint 2B1）

元数据上传的唯一写入口。**只接收 JSON 元数据**；照片二进制、读取/导出、claim/recovery 在 Sprint 2B2。

```http
POST /v1/sync/push
Authorization: Bearer $DEVICE_KEY
Content-Type: application/json
```

- 必须**设备 key** + `sync:write` scope；client key 返回 403。
- `account_id` 只来自鉴权上下文；body/query 里的 `accountId` 会被忽略。
- 请求形状与 iOS `SyncPushRequest` 一致（字段名 camelCase）：

```json
{
  "batchId": "5D1F0C2A-0000-4000-8000-000000000000",
  "sentAt": "2026-10-27T12:00:00Z",
  "schemaVersion": 1,
  "changes": {
    "meals": [
      {
        "id": "00000000-0000-4000-8000-000000000001",
        "occurredAt": "2026-10-27T10:30:00Z",
        "businessDay": "2026-10-27",
        "mealType": "lunch",
        "name": "牛肉面",
        "items": [
          {
            "id": "00000000-0000-4000-8000-000000000002",
            "name": "牛肉面",
            "calories": 550,
            "protein": 25,
            "carbs": 60,
            "fat": 15,
            "source": "official"
          }
        ],
        "photos": [
          { "index": 0, "contentType": "image/jpeg", "sizeBytes": 182344, "sha256": "<64 hex>" }
        ],
        "clientUpdatedAt": "2026-10-27T11:59:00Z"
      }
    ],
    "weights": [],
    "journals": [],
    "advices": [],
    "healthSnapshots": [],
    "workouts": [],
    "deletions": [
      { "entityType": "meal", "id": "00000000-0000-4000-8000-000000000003", "clientUpdatedAt": "2026-10-27T11:59:30Z" }
    ]
  }
}
```

- `photos` 在 push 里只是 manifest（`index`/`contentType`/`sizeBytes`/`sha256`），只校验形状；
  二进制走 §照片二进制的三个端点。
- `healthSnapshots` 的 `healthKit` / `garmin` 原样存 JSON；内嵌 `workouts` 同时写 `workouts` 表。
- 响应：

```json
{
  "batchId": "5D1F0C2A-0000-4000-8000-000000000000",
  "accepted": {
    "meals": 1,
    "weights": 0,
    "journals": 0,
    "advices": 0,
    "healthSnapshots": 0,
    "workouts": 0,
    "deletions": 1
  },
  "skipped": 0,
  "conflicts": 0,
  "serverTime": "2026-10-27T12:00:01Z"
}
```

写入语义：

| 主题 | 行为 |
|---|---|
| 幂等 | 先查 `sync_batches(account_id, batch_id)`；命中直接返回首次响应，同一 `batchId` 重试不重复写 |
| LWW | `clientUpdatedAt` 更旧或相等 → `skipped++`，不覆盖；写入成功时刷新 `server_updated_at_ms` |
| 餐食 | 按 `(account_id, id)` upsert 父行；同一事务内删除旧 `food_items` 再按数组顺序插入，`position` = 下标 |
| 小记 | 自然键 `(account_id, business_day)`；不同 id 撞同日 → `conflicts++`，不产生第二行 |
| 建议 | 自然键 `(account_id, business_day, channel)`；同渠道一条，不同渠道可多条 |
| 健康快照 | 自然键 `(account_id, date_ms)`；同 `date` 不同 id → `conflicts++` |
| 运动 | 按 `(account_id, id)` upsert；`snapshot_date_ms = startOfDay(startAt)`；顶层与快照内嵌按 id 去重 |
| 删除 | `deleted_at_ms = max(existing, clientUpdatedAt)`；餐食同时清理 `food_items` / `photos` 行与照片的 R2 对象；重复删除幂等；目标行不存在时记 `skipped`（2B1 无独立 tombstones 表） |

限制与错误：

- `schemaVersion` 必须为 `1`，否则 422。
- `changes` 总条数（7 个数组之和）≤ `MAX_BATCH_RECORDS`（默认 100），超出 413。
- 请求体 ≤ `MAX_PAYLOAD_BYTES`（默认 5MB），超出 413。
- 非法 ID/日期/枚举 → 422；错误只含字段路径与约束，不回显 key 或正文。
- 软删除会释放自然键，允许同一天用新 id 重新创建小记/建议/健康快照。

### 照片二进制（Sprint 2B2A）

一张餐食最多 5 张照片（`index` 0–4），二进制不进 push 批次，单独上传；R2 桶保持私有，
任何响应都不返回 R2 key 或 URL。

```http
PUT /v1/meals/{id}/photos/{index}
Authorization: Bearer $DEVICE_KEY
Content-Type: image/jpeg
X-Content-SHA256: <可选，64 hex>

<原始二进制字节>
```

- `Content-Type` 只接受 `image/jpeg` / `image/png`（忽略大小写与 `; charset=...` 参数），其他 **415** `unsupported_media_type`。
- 空 body → **422**；超过 `MAX_PHOTO_BYTES`（默认 5MB）→ **413**；`index` 不是 0–4 的整数 → **422**。
- 可选 `X-Content-SHA256`：必须等于服务端计算的 SHA-256，否则 **422**（不落盘）。
- 餐食必须属于当前账户且未软删，否则 **404**（跨账户同样 404，不泄露存在性）。
- R2 key：`{account_id}/meals/{meal_id}/{index}/{sha256}.{jpg|png}`；同内容天然同 key。
- 同 index 已有同 sha256 + 同类型 → 幂等 **200**（不重写 R2）；否则先 `put` 新对象、再 upsert
  `photos` 行，成功后删除旧 R2 对象；D1 写失败会回删新对象（不留孤儿）。
- 响应（200）：

```json
{
  "mealId": "00000000-0000-4000-8000-000000000001",
  "index": 0,
  "contentType": "image/jpeg",
  "sizeBytes": 182344,
  "sha256": "<64 hex>"
}
```

`GET`：返回原始字节，响应头 `Content-Type`、`ETag: "<sha256>"`、`Cache-Control: private, max-age=3600`、
`Content-Disposition: inline`。餐食或照片不存在 → 404；D1 行存在但 R2 对象缺失 → 404 并记
`photo_object_missing`（日志不含 key）。不支持 `Range`。

`DELETE`：删除 D1 行 + R2 对象，返回 **204**（无 body）；重复删除仍 204（幂等）；
餐食不存在或跨账户 → 404。

与 push 的关系：`photos` 是 manifest。餐食被接受时，manifest **之外**的旧 `photos` 行连同 R2
对象一起清理（例如从 3 张改成 1 张）；manifest 内的旧行保留，等客户端随后 `PUT` 覆盖，
不会被清理。软删餐食会同时清理它的照片行与 R2 对象。R2 清理在 D1 提交成功后 best-effort 执行，
失败只记 `photo_object_cleanup_failed`（不含 key），不影响已提交的元数据。

### 读取、导出与账户删除（Sprint 2B2B）

#### 读取 scope

| 端点 | 设备 key | client key |
|---|---|---|
| `/v1/meals`、`/v1/meals/{id}` | `read:self` | `read:meals` |
| `/v1/weights`、`/v1/health-snapshots`、`/v1/workouts` | `read:self` | `read:health` |
| `/v1/journals` | `read:self` | `read:journal` |
| `/v1/advices` | `read:self` | `read:advice` |
| `/v1/export` | `read:self` | 全部 5 个 `read:*` |

设备 key 只需 `read:self`（默认 scope 已含）；client key 必须显式持有对应 `read:*`，否则 **403**。
`account_id` 只来自鉴权上下文：query/body 里的 `accountId` 一律忽略。

#### 响应 envelope

```json
{
  "schemaVersion": 1,
  "generatedAt": "2026-10-28T01:00:00.000Z",
  "timeZone": "UTC",
  "businessDayBoundaryHour": 4,
  "data": [],
  "page": { "limit": 100, "nextCursor": null }
}
```

- 列表 `data` 为数组并带 `page`；`/v1/meals/{id}` 的 `data` 为对象且**没有** `page`。
- `timeZone` 固定 `UTC`、`businessDayBoundaryHour` 固定 `4`：服务端不知道也不重算客户端时区，
  所有 `businessDay` 都由 App 计算后随 push 上传，服务端只做字符串比较（`YYYY-MM-DD` 字典序即时间序）。
- 时间统一输出 UTC ISO8601（毫秒精度）；所有读取响应带 `Cache-Control: no-store`。

#### 分页

- `limit`：默认 100，范围 1–200；非整数/越界 → **400**。
- `cursor`：上一页的 `page.nextCursor`（不透明 base64url），携带 `(排序键, id)`。
  服务端用 `(sortKey, id)` keyset 分页（`LIMIT ?+1` 判断是否有下一页），不用 OFFSET，
  滚动期间新增/删除数据也不会重复或跳条。
- 排序：meals/journals/advices 按 `businessDay DESC, id DESC`；weights 按 `occurredAt DESC`；
  health-snapshots 按 `date DESC`；workouts 按 `startAt DESC`。
- `nextCursor` 为 `null` 表示没有下一页。
- 游标与资源类型绑定：把 meals 的游标用到 weights（或伪造/损坏的游标）→ **400**。

#### 过滤

| 端点 | 参数 | 语义 |
|---|---|---|
| meals / journals / advices | `businessDayFrom`、`businessDayTo` | `YYYY-MM-DD`，`from` 含、`to` 排他；`2026-02-30` 这类不存在的日期同样拒绝 |
| weights / health-snapshots / workouts | `from`、`to` | ISO8601（必须带时区），`from` 含、`to` 排他 |
| advices | `channel` | `journal` / `exercise`（其他值 400） |

- 非法参数 → **400 `bad_request`**；错误信息只带参数名，不回显参数值。
- 列表默认排除软删（`deleted_at_ms IS NOT NULL`）；空结果仍是 200 + `data: []`。

#### 字段

餐食（列表与详情一致）：

```json
{
  "id": "UUID",
  "occurredAt": "2026-10-27T10:30:00.000Z",
  "businessDay": "2026-10-27",
  "mealType": "lunch",
  "name": "牛肉面",
  "items": [{ "id": "UUID", "name": "牛肉面", "calories": 550, "protein": 25, "carbs": 60, "fat": 15, "source": "official" }],
  "photos": [{ "index": 0, "contentType": "image/jpeg", "sizeBytes": 182344, "sha256": "<64 hex>", "url": "/v1/meals/UUID/photos/0" }],
  "clientUpdatedAt": "2026-10-27T11:59:00.000Z",
  "serverUpdatedAt": "2026-10-27T12:00:01.000Z"
}
```

- `items` 按上传时的数组顺序（`position`）返回；`source` 缺省为 `null`。
- 照片只给 `{index, contentType, sizeBytes, sha256, url}`，`url` 是**相对路径**，
  取二进制要带 key 请求 `/v1/meals/{id}/photos/{index}`；响应不含 R2 key、`account_id` 或二进制。
- 其余实体：weight `id/occurredAt/weightKg/`；journal `id/businessDay/date/text/`；
  advice `id/businessDay/date/content/generatedAt/modelTag/channel/`；
  workout `id/uuid/activityType/durationMinutes/energyKcal/startAt/`；
  都额外带 `clientUpdatedAt`/`serverUpdatedAt`。
- health-snapshot：`id/date/healthKit/garmin/workouts/syncedAt/...`；`healthKit`/`garmin` 解析为对象，
  缺失为 `null`，JSON 损坏时降级为 `null` 并记 `health_snapshot_json_corrupt`（**不 500**）；
  `workouts` 是该快照归属日（UTC 自然日）的运动，跨账户不会串数据。
- 详情 404：不存在、跨账户、已软删返回**同一个**错误体，不泄露存在性。

#### GET /v1/export

```json
{
  "schemaVersion": 1,
  "generatedAt": "2026-10-28T01:00:00.000Z",
  "timeZone": "UTC",
  "businessDayBoundaryHour": 4,
  "data": {
    "meals": [], "weights": [], "journals": [], "advices": [], "healthSnapshots": [], "workouts": []
  }
}
```

- 不分页（MVP 全量）；大账户的流式/分批导出留 Sprint 2C。
- 不含设备 key / client key / token 哈希 / Garmin 凭据 / `account_id` / R2 key / 照片二进制。
- 照片只给元数据 + 相对 URL：`includePhotos` 接受 `true|false`（默认 false），当前两种取值输出相同
  （都不内联二进制，保留给未来的 inline 策略）。
- `includeDeleted` 默认 false；`true` 时包含软删墓碑，并在**每条**记录上带 `deletedAt`
  （未删为 `null`）。其他取值 → 400。

#### DELETE /v1/account

- 设备 key + `account:delete`；client key 或 scope 不足 → 403。只能删自己的账户。
- 硬删（用户确认后立即执行，不做 30 天墓碑）：业务记录的删除仍由 push 软删，账户删除是真删。
- 顺序：① 按 `{account_id}/` 前缀列出并删除 R2 照片对象（分块 500）→ ② 一个 D1 batch 删除
  `food_items`/`photos`/`meals`/`weights`/`journals`/`advices`/`health_snapshots`/`workouts`/
  `api_clients`/`devices`/`auth_identities`/`sync_batches`/`accounts` 中该账户的行。
  选先 R2 后 D1 的原因：若先删 D1，设备行消失、旧 key 立即 401，剩下的 R2 对象就再没人能删（
  违反"不要报告成功但留数据"）。
- R2 删除失败 → **500 `internal_error`** 且 D1 未改动（客户端可用同一个 key 重试，不会留下无人可删的对象）。
- 成功返回 200：`{ "deleted": true, "accountId": "..." }`。
- 之后旧设备 key / client key 立即 **401**；重复删除同样 401（账户已不存在）。

### 凭据语义

- 设备 key：`fjdev_<base64url(32B)>`，scope `sync:write, read:self, clients:manage, account:delete`。
- client key：`fjread_<base64url(32B)>`，scope 只能是 `read:meals, read:health, read:journal, read:advice, read:photos`。
- 服务端只存 `HMAC-SHA256(API_KEY_PEPPER, key)` 的 hex 与 10 字符展示前缀；明文只在创建响应里出现一次。
- 错误码：400 `bad_request`、401 `unauthorized`（缺失/无效/已撤销）、403 `forbidden`（scope 不足、client key 调设备端点）、
  404 `not_found`（含跨账户资源）、413 `payload_too_large`、415 `unsupported_media_type`（照片类型不支持）、
  422 `validation_failed`、429 `rate_limited`、500 `internal_error`。
  错误体形如 `{ "code", "message", "requestId" }`，不回显 key、令牌或请求体。
- 注册限流：同一 IP 每小时 5 次（内存实现，单 isolate；生产交给 Cloudflare WAF/Rate Limiting）。
- `account_id` 只来自鉴权上下文，body/query 传入的 `accountId` 会被忽略。

## 目录

```text
server/
├── migrations/0001_init.sql   # 全量 schema（accounts/devices/clients/业务表/sync_batches）
├── src/
│   ├── index.ts               # Worker 入口、requestId、统一错误处理
│   ├── router.ts              # /v1 路由挂载
│   ├── routes/{health,devices,clients,me,sync,photos,read,export,account}.ts
│   ├── sync/schema.ts         # push 请求 Zod 契约
│   ├── sync/store.ts          # push 的 D1 写入（幂等/LWW/自然键/软删/照片 manifest 清理）
│   ├── photos/store.ts        # 照片：R2 key 命名/摘要/写入替换删除（无孤儿）
│   ├── read/query.ts          # 读取：limit/cursor/业务日/时间参数 + 游标编解码 + envelope
│   ├── read/store.ts          # 读取：keyset 分页 SQL、DTO、健康快照解析、全量导出查询
│   ├── account/store.ts       # 账户删除：R2 对象 + D1 全表的硬删
│   ├── auth.ts                # key 生成/哈希/鉴权中间件/scope（含 requireReadScope）
│   ├── db.ts                  # D1 行类型与账户作用域查询
│   ├── ids.ts                 # key、ID、base64url
│   ├── rate-limit.ts          # 注册限流
│   ├── errors.ts              # APIError / 错误体
│   ├── validation.ts          # Zod 校验入口
│   └── util/time.ts           # epoch ms ↔ ISO
├── test/                      # health / auth / devices / clients / isolation / sync / photos / read / export / account
├── openapi.yaml
└── wrangler.toml
```

## 部署前（本 Sprint 不执行）

1. `npx wrangler d1 create foodjournal-db`，把 `database_id` 填进 `wrangler.toml`（当前是本地占位全 0）。
2. 创建 R2 私有桶 `foodjournal-photos`（不要开公开访问）。
3. `npx wrangler secret put REGISTRATION_TOKEN` / `API_KEY_PEPPER`（值用 `openssl rand -base64 48` 生成并存入密码管理器）。
4. `npx wrangler d1 migrations apply DB --remote` → `npx wrangler deploy` → 冒烟 `/v1/health`。

步骤 1–4 需本人操作，见 `docs/人工操作SOP.md`。

## 备注：npm peer 解析

`server/.npmrc` 里 `legacy-peer-deps=true` 是为了绕过 npm 10 arborist 在解析 vitest 4 可选 peer
（`@vitejs/devtools-*` → `vitest`）链时的 `Cannot read properties of null (reading 'edgesOut')` 崩溃。
必需 peer（`vitest` / `@vitest/runner` / `@vitest/snapshot`）都已在 `package.json` 显式声明。
