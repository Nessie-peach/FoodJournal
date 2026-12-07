# Sprint 2B1 交接文档：云端元数据 Push 协议

> 交接对象：coding subagent
> 子代理模型：`deepseek/deepseek-flash`，effort = `max`
> 仓库：`<repo-root>`
> 当前状态：Sprint 2A 完成，`server/` 44 tests / 0 failures；D1 schema 与设备/client 鉴权已就绪。
> 本 Sprint 只做 **`POST /v1/sync/push` 元数据上传**；照片 R2、读取/导出放到 Sprint 2B2。
> 不登录/部署 Cloudflare；不提交 git；不修改 iOS/docs/README/project.yml。

---

## 1. 目标与范围

### 1.1 要做

1. `POST /v1/sync/push`：接收 App 的 `SyncPushRequest`，写入 D1。
2. 设备 key 鉴权 + `sync:write` scope；账户隔离。
3. 幂等批次（`sync_batches`）；LWW 冲突；软删除。
4. 餐食父行 + `food_items` 子行替换；体重/小记/建议/健康快照/运动 upsert。
5. 自然键约束：小记一日一篇、建议同日同渠道一条、健康快照一日一条。
6. 测试：`server/test/sync.test.ts`（新增），覆盖成功/幂等/LWW/子行/自然键/删除/隔离/限制。
7. 更新 `server/README.md` 的 Sprint 2B1 端点说明与示例（不含真实 key）。

### 1.2 不做

- 不实现照片二进制上传/读取（Sprint 2B2）。
- 不实现 `GET /v1/meals|weights|journals|advices|health-snapshots|workouts|export`（2B2）。
- 不实现 `DELETE /v1/account`、claim、recovery code。
- 不登录、不部署、不创建远程 D1/R2、不设置生产 secret。
- 不改 iOS 源码、docs、README、project.yml。
- 不提交 git。

---

## 2. 现有代码地图

```text
server/src/
├── index.ts            # Hono app + 统一错误
├── router.ts           # /v1 路由挂载；在此加入 pushRoutes
├── auth.ts             # requireAuth / requireDevice / requireScope / hashToken
├── db.ts               # D1 helpers；可加 push 查询/写入
├── env.ts              # DB / PHOTOS / REGISTRATION_TOKEN / API_KEY_PEPPER
├── errors.ts           # APIError
├── ids.ts              # newId / key prefix
├── validation.ts       # parseJsonBody
├── rate-limit.ts
├── util/time.ts        # nowMs / toIso
└── routes/{health,devices,clients,me}.ts
test/helpers.ts         # registerDevice / createClient / DB 断言
migrations/0001_init.sql
```

复用 `registerDevice` 测试 helper；新增 `push` 测试文件。

---

## 3. 请求契约

### 3.1 鉴权

```http
POST /v1/sync/push
Authorization: Bearer fjdev_...
Content-Type: application/json
```

- 必须设备 key（client key 403）。
- 必须 `sync:write` scope。
- `account_id` 只来自鉴权上下文；body/query 中的 `accountId` 必须被忽略（测试）。

### 3.2 JSON 形状（与 iOS `CloudDTO` 一致）

```json
{
  "batchId": "5D1F...UUID",
  "sentAt": "2026-10-27T12:00:00Z",
  "schemaVersion": 1,
  "changes": {
    "meals": [
      {
        "id": "UUID",
        "occurredAt": "2026-10-27T18:32:00Z",
        "businessDay": "2026-10-27",
        "mealType": "dinner",
        "name": "麦当劳巨无霸套餐",
        "items": [
          {
            "id": "UUID",
            "name": "巨无霸",
            "calories": 550,
            "protein": 25,
            "carbs": 45,
            "fat": 30,
            "source": "official"
          }
        ],
        "photos": [
          { "index": 0, "contentType": "image/jpeg", "sizeBytes": 182344, "sha256": "hex" }
        ],
        "clientUpdatedAt": "2026-10-27T11:59:00Z"
      }
    ],
    "weights": [
      { "id": "UUID", "occurredAt": "...", "weightKg": 70.5, "clientUpdatedAt": "..." }
    ],
    "journals": [
      { "id": "UUID", "businessDay": "2026-10-27", "date": "...", "text": "...", "clientUpdatedAt": "..." }
    ],
    "advices": [
      {
        "id": "UUID", "businessDay": "2026-10-27", "date": "...",
        "content": "...", "generatedAt": "...", "modelTag": "glm-4.7",
        "channel": "journal", "clientUpdatedAt": "..."
      }
    ],
    "healthSnapshots": [
      {
        "id": "UUID",
        "date": "2026-10-27T00:00:00Z",
        "healthKit": {
          "activeKcal": 620, "restingKcal": 1650, "sleepMinutes": 412,
          "sleepStart": "...", "sleepEnd": "...", "avgHR": 68,
          "hrvMS": 42, "hrvSource": "apple-sdnn"
        },
        "garmin": {
          "hrvLastNightAvg": 46, "hrvWeeklyAvg": 44,
          "hrvBaselineLow": 38, "hrvBaselineHigh": 52, "hrvMetric": "RMSSD",
          "bodyBatteryCurrent": 62, "stressAvg": 31,
          "deepSleepMin": 88, "remSleepMin": 96, "sleepScore": 81,
          "steps": 8421, "activeKcal": 610, "restingKcal": 1602,
          "sleepTotalMin": 405, "lightSleepMin": 221, "avgSleepStress": 22,
          "stressMax": 55, "bodyBatteryCharged": 40, "bodyBatteryDrained": 35,
          "hrvStatus": "BALANCED", "restingHeartRate": 54
        },
        "workouts": [
          { "id": "W-1", "uuid": "W-1", "activityType": "running",
            "durationMinutes": 32, "energyKcal": 280, "startAt": "..." }
        ],
        "syncedAt": "...", "clientUpdatedAt": "..."
      }
    ],
    "workouts": [
      { "id": "W-1", "uuid": "W-1", "activityType": "running",
        "durationMinutes": 32, "energyKcal": 280, "startAt": "..." }
    ],
    "deletions": [
      { "entityType": "meal", "id": "UUID", "clientUpdatedAt": "..." }
    ]
  }
}
```

- 所有日期 ISO8601；Zod 校验后转 epoch ms。
- `photos` 在 2B1 **只校验形状、不写照片表**；2B2 处理二进制与 `photos` 表。
- `healthSnapshots` 的 `healthKit`/`garmin` 以 JSON 文本存 D1 的 `healthkit_json`/`garmin_json`；`workouts` 同时 upsert 到 `workouts` 表。
- `workouts` 顶层与快照内可能重复；按 `(account_id,id)` 幂等 upsert。

### 3.3 限制

- `schemaVersion` 必须为 1，否则 422/409。
- `changes` 总条数（各数组 + deletions）≤ **100**；超过 413/422。
- 请求体 ≤ **5MB**（不含后续照片）；超过 413。
- 所有 ID/日期/枚举校验失败 → 422，返回字段级错误（不回显完整正文）。
- 空 `changes` 可以返回 200 accepted 全 0（但测试幂等仍需 batchId）。

---

## 4. 写入语义

### 4.1 幂等

- 先查 `sync_batches(account_id,batch_id)`。
- 已存在：直接返回存储的 `response_json`（同一 batchId 重试不重复写）。
- 成功后写入 `sync_batches`（响应 JSON + received_at_ms）。
- 失败不写 `sync_batches`；调用方可重试。

### 4.2 LWW

- 每条记录有 `clientUpdatedAt`。
- 若目标行已存在且 `existing.client_updated_at_ms > incoming`：跳过并 `skipped++`；不覆盖。
- 相等：视为幂等，跳过或覆盖均可；建议 `skipped++` 避免无意义写。
- 更新时 `server_updated_at_ms = now`。
- 自然键冲突（同日期/渠道但不同 id）：`conflicts++`，跳过（不抛 500）；保持唯一索引不炸。
- 删除：`deleted_at_ms = max(existing.deleted_at_ms, incoming clientUpdatedAt)`；若 incoming 更旧且已删，跳过。

### 4.3 各实体

| 实体 | 语义 |
|---|---|
| `meals` | 按 `(account_id,id)` upsert；**同事务删除旧 food_items 再按数组顺序插入**；`photos` 暂不写 |
| `food_items` | 父行替换：`position` = 数组下标；`source` 可空 |
| `weights` | 按 id upsert；`occurred_at_ms` |
| `journals` | 自然键 `(account_id,business_day)`；存在则更新 text/date/client_updated；不同 id → conflict |
| `advices` | 自然键 `(account_id,business_day,channel)`；存在则更新 content/generated/model/channel；不同 id → conflict |
| `health_snapshots` | 自然键 `(account_id,date_ms)`（自然日 00:00）；存在则更新 JSON/synced/client；不同 id → conflict |
| `workouts` | 按 `(account_id,id)` upsert；`snapshot_date_ms = startOfDay(startAt)`；`uuid` 保留 |
| `deletions` | entityType: `meal/weight/journal/advice/healthSnapshot/workout`；软删；meal 同时删 food_items/photos 行（R2 留 2B2） |

- 所有写操作尽量放在一个 `env.DB.batch()`；如果 D1 batch 不能覆盖条件更新，使用预查询 + batch，确保同批原子性（以当前 D1 行为为准，测试验证）。
- `server_updated_at_ms` 统一 `nowMs()`。
- 不写 `account_id` 来自 body；只用 `c.get('principal').accountId`。

### 4.4 响应

```json
{
  "batchId": "UUID",
  "accepted": {
    "meals": 1, "weights": 0, "journals": 0, "advices": 0,
    "healthSnapshots": 1, "workouts": 1, "deletions": 1
  },
  "skipped": 0,
  "conflicts": 0,
  "serverTime": "2026-10-27T12:00:01Z"
}
```

- 与 iOS `SyncPushResponse` 字段一致（camelCase）。
- 错误统一 `{code,message,requestId}`；不回显 key/body。

---

## 5. 测试要求

新增 `server/test/sync.test.ts`（可拆分 `push.test.ts`），至少：

1. 无/错 key → 401；client key → 403；设备有 scope → 200。
2. 空 changes → 200 accepted 全 0。
3. meal 插入：父行 + items 顺序；再次 push 同 id 更新且**不残留旧 items**。
4. weight/journal/advice/healthSnapshot/workout 插入与更新。
5. journal 同 businessDay 不同 id → conflict/skipped，不产生第二行。
6. advice 同 businessDay/channel → 一条；不同 channel → 两条。
7. healthSnapshot 同 date 不同 id → conflict/skipped。
8. 删除：meal 删除软删 + 子行清理；其他实体软删；重复删除幂等。
9. LWW：旧 `clientUpdatedAt` 不覆盖新值；新值覆盖旧值。
10. 幂等：同 batchId 重放不重复写，返回同响应。
11. 账户隔离：A 的 push 不影响 B；不能通过 body/query 注入 accountId。
12. 限制：>100 条 / schemaVersion 错 / 非法日期 / 超大 body → 4xx。
13. 响应字段与计数准确；无 token/body 泄漏。

测试用 `SELF.fetch` + `registerDevice` helper；直接查 D1 断言。不要打印完整 key。

---

## 6. 命令

```bash
export NODE_HOME="$TMPDIR/node/node-v22.23.4-darwin-arm64"
export PATH="$NODE_HOME/bin:$PATH"
cd <repo-root>/server

npm test
npm run typecheck
npx wrangler d1 migrations apply DB --local
```

- 不要 `wrangler login/deploy`。
- 不要在仓库创建临时目录（用 `$TMPDIR`）。
- 不要修改 iOS/docs/README/project.yml；不要提交 git。

---

## 7. 验收

- [ ] `npm test` 全部通过（给出测试数/0 failures）。
- [ ] `npm run typecheck` 通过。
- [ ] push 端点鉴权/scope/账户隔离/幂等/LWW/子行替换/自然键/删除均有测试。
- [ ] D1 表无重复行；`server_updated_at_ms` 更新。
- [ ] 无真实密钥/完整 key 入库或日志；`.dev.vars` 仍未跟踪。
- [ ] 未实现照片/读取端点（2B2）。
- [ ] 报告：文件、命令、测试数、剩余问题、下一步 2B2。

---

## 8. 禁止事项

- 不修改 iOS、docs、README、project.yml。
- 不提交 git；不登录/部署；不写真实 secret。
- 不删除/跳过现有测试。
- 不把照片二进制塞进 push（留给 2B2）。
- 不在错误响应/日志中回显请求体、key、健康数值。

---

> **后续状态（2026-12-07，分支 `fix/today-entry-and-api`）**：本文中「不提交 git / 当前状态」均为当时范围声明。
> `server/` 现已入库（`b4a8cb4`），`npm test` **169/169 通过**、`npm run typecheck` 通过；尚未部署到 Cloudflare，staging secrets 待人工写入。
> 客户端与云同步的遗留问题见 `docs/已知问题.md`。
