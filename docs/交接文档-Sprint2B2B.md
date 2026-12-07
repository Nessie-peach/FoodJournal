# Sprint 2B2B 交接文档：读取/导出 API 与账户删除

> 交接对象：coding subagent
> 子代理模型：`deepseek/deepseek-flash`，effort = `max`
> 仓库：`<repo-root>`
> 当前状态：Sprint 2A + 2B1 完成，`server/` 83 tests；Sprint 2B2A 照片 R2 由并行子代理完成（若尚未完成，先读其交接与代码；不要重做）。
> 本 Sprint 做只读列表/详情/导出与账户删除；不登录/部署；不提交 git；不改 iOS/docs/README/root project.yml。

---

## 1. 目标

1. `GET /v1/meals`、`/v1/meals/{id}`（含 items + photos 元数据，不含二进制）。
2. `GET /v1/weights`、`/v1/journals`、`/v1/advices`、`/v1/health-snapshots`、`/v1/workouts`。
3. `GET /v1/export`：全量数据对象；照片只返回元数据/URL；不含凭据。
4. `DELETE /v1/account`：设备 key + `account:delete`，硬删 D1 行 + R2 对象。
5. 游标分页、日期/业务日过滤、scope 校验、账户隔离、错误码。
6. 测试：`read.test.ts`、`export.test.ts`、`account.test.ts`；更新 README/openapi。

### 不做

- 不做写接口（push 已有）、照片上传（2B2A 已做）、claim/recovery。
- 不做 Web 管理后台、CORS、统计聚合 `/v1/stats`。
- 不登录/部署；不改 iOS/docs；不提交 git。

---

## 2. 现有代码

```text
server/src/
├── routes/{health,devices,clients,me,sync}.ts
├── routes/photos.ts            # 2B2A 新增；若存在，复用 meal 归属校验
├── sync/{schema,store}.ts
├── auth.ts                     # requireAuth/requireDevice/requireScope
├── db.ts                       # D1 helpers
├── env.ts                      # DB/PHOTOS
├── errors.ts
└── router.ts
server/migrations/0001_init.sql
server/test/helpers.ts
```

D1 表：`accounts/devices/api_clients/meals/food_items/photos/weights/journals/advices/health_snapshots/workouts/sync_batches`。所有业务表带 `account_id`，查询必须强制过滤。

---

## 3. 读取 scope

| 端点 | device key | client key |
|---|---|---|
| meals/detail/photos | `read:self` | `read:meals`（照片需 `read:photos`） |
| weights | `read:self` | `read:health` |
| health-snapshots/workouts | `read:self` | `read:health` |
| journals | `read:self` | `read:journal` |
| advices | `read:self` | `read:advice` |
| export | `read:self` | 需要全部 `read:meals/read:health/read:journal/read:advice/read:photos` |

实现一个 `requireReadScope(scope)`：
- device principal 且有 `read:self` → 放行；
- client principal 且有指定 scope → 放行；
- 否则 403。
不要通过修改注册 scope 破坏 2A 测试；不要接受 body/query 的 accountId。

---

## 4. 响应格式与分页

### 4.1 列表 envelope

```json
{
  "schemaVersion": 1,
  "generatedAt": "2026-10-28T01:00:00Z",
  "timeZone": "Asia/Shanghai",
  "businessDayBoundaryHour": 4,
  "data": [],
  "page": { "limit": 100, "nextCursor": "opaque-or-null" }
}
```

- `data` 为数组；`/v1/meals/{id}` 为对象，仍包 envelope。
- `timeZone` 可用 `UTC`（服务端不知道客户端时区）；**重要**：在 README 说明所有 `businessDay` 由 App 上传，服务端不重算时区。
- 日期输出 ISO8601（Z/UTC 或带偏移均可，固定一种）。建议统一 `toIso()` UTC。

### 4.2 分页

- `limit` 默认 100，最大 200；非法 → 400/422。
- `cursor` 为 base64url 的不透明字符串（编码最后一条的 `(sortKey,id)`）；无效 → 400。
- 排序：
  - meals/journals/advices：`business_day DESC, id DESC`（或 date DESC）；
  - weights：`occurred_at_ms DESC, id DESC`；
  - health-snapshots：`date_ms DESC, id DESC`；
  - workouts：`start_at_ms DESC, id DESC`。
- 返回 `nextCursor`（没有更多为 null）。
- SQL 用 `LIMIT ?+1` 判断是否有下一页；不要 offset。

### 4.3 过滤

- meals/journals/advices：`businessDayFrom` / `businessDayTo`（`YYYY-MM-DD`，to 排他）；非法 400。
- weights/health-snapshots/workouts：`from` / `to`（ISO8601，from 含、to 排他）。
- advices 额外 `channel=journal|exercise`。
- 默认排除 `deleted_at_ms IS NOT NULL`；`/v1/export?includeDeleted=true` 可含墓碑（默认 false）。
- 空结果返回 200 + `data: []`。

---

## 5. 各端点返回字段

### 5.1 Meal

列表/详情字段：

```json
{
  "id": "UUID",
  "occurredAt": "...",
  "businessDay": "2026-10-27",
  "mealType": "dinner",
  "name": "...",
  "items": [{"id":"...","name":"...","calories":0,"protein":0,"carbs":0,"fat":0,"source":null}],
  "photos": [{"index":0,"contentType":"image/jpeg","sizeBytes":123,"sha256":"...","url":"/v1/meals/UUID/photos/0"}],
  "clientUpdatedAt": "...",
  "serverUpdatedAt": "..."
}
```

- 列表只返回未删除；详情 404 不泄露存在性。
- `photos` 从 D1 查，`url` 为相对路径；不含 R2 key。
- 不要返回 `account_id`/内部 R2 key。

### 5.2 Weight

`id/occurredAt/weightKg/clientUpdatedAt/serverUpdatedAt`。

### 5.3 Journal

`id/businessDay/date/text/clientUpdatedAt/serverUpdatedAt`。

### 5.4 Advice

`id/businessDay/date/content/generatedAt/modelTag/channel/clientUpdatedAt/serverUpdatedAt`。

### 5.5 HealthSnapshot

```json
{
  "id":"UUID","date":"...","healthKit": {...}|null,"garmin": {...}|null,
  "workouts":[...],"syncedAt":"...","clientUpdatedAt":"...","serverUpdatedAt":"..."
}
```

- `healthkit_json`/`garmin_json` 解析为对象；损坏 JSON 返回 null/空对象并记录错误，不 500。
- `workouts` 从 `workouts` 表按 `snapshot_date_ms` 或 date 查询；不要重复顶层重复。
- 不返回 account_id。

### 5.6 Workout

`id/uuid/activityType/durationMinutes/energyKcal/startAt/clientUpdatedAt/serverUpdatedAt`。

### 5.7 Export

```json
{
  "schemaVersion":1,
  "generatedAt":"...",
  "timeZone":"UTC",
  "businessDayBoundaryHour":4,
  "data":{
    "meals":[...],"weights":[...],"journals":[...],"advices":[...],
    "healthSnapshots":[...],"workouts":[...]
  }
}
```

- `includePhotos=false` 默认：照片只元数据 + URL；`includePhotos=true` 可包含 `url`（仍不内联二进制）。
- `includeDeleted=false` 默认；true 含 `deletedAt`。
- 不分页全量导出可能大；MVP 可全量；记录限制/流式留 2C。
- 不包含 Garmin 凭据/LLM Key/设备 key/account_id。
- 需要全部 read scope（device 的 read:self 放行）。

### 5.8 `DELETE /v1/account`

- 设备 key + `account:delete`。
- 只能删除自己账户。
- 删除顺序/事务：
  1. 收集 R2 keys（`{account_id}/` 前缀；`PHOTOS.list({prefix})` 分页）。
  2. D1 删除：`food_items/photos/meals/weights/journals/advices/health_snapshots/workouts/api_clients/devices/auth_identities/sync_batches/accounts`（按 account_id）。
  3. 删除 R2 对象。
  4. 返回 `{deleted:true,accountId}`。
- 删除后旧设备 key/client key 必须 401；重复删除可 401（账户不存在）或幂等 200，固定并测试。
- R2 删除失败要记录并返回可重试错误，不要报告成功但留数据。
- 不做 30 天墓碑保留（账户删除按用户确认立即硬删）；业务记录删除仍由 push 软删。

---

## 6. 测试

新增 `server/test/read.test.ts`、`export.test.ts`、`account.test.ts`：

- 注册/推送 seed 数据；只读 client key 的 scope 校验；device read:self。
- 列表筛选/分页（limit/cursor/nextCursor/null）；空结果。
- 详情 404 跨账户/已删除；不泄露 existence。
- meals 含 items/photos 元数据；photos URL 不泄露 R2 key。
- health snapshot JSON 解析/损坏 JSON 降级；workouts 归属。
- export 默认不含二进制/凭据；includeDeleted；scope 不足 403。
- account delete：D1 全清、R2 清空、旧 key 401；跨账户不能删；重复删除行为。
- 无 token 401、错 scope 403、limit 超限 4xx。
- 不打印 key/健康正文。

---

## 7. 命令

```bash
export NODE_HOME="$TMPDIR/node/node-v22.23.4-darwin-arm64"
export PATH="$NODE_HOME/bin:$PATH"
cd <repo-root>/server

npm test
npm run typecheck
npx wrangler d1 migrations apply DB --local
```

- 不 `wrangler login/deploy`；不写真实 secret；不在仓库建临时目录。
- 只改 server/；不改 iOS/docs/README/project.yml；不提交 git；不删除/跳过测试。

---

## 8. 验收

- [ ] `npm test` 全绿（报告数/0 failures）。
- [ ] `npm run typecheck` 通过。
- [ ] 所有读取端点有 scope/账户隔离/筛选/分页/404 测试。
- [ ] export 不含二进制/凭据；includeDeleted 行为明确。
- [ ] account delete 清 D1+R2，旧 key 立即 401，跨账户不可删。
- [ ] R2 私有；错误/日志不回显 key/健康正文。
- [ ] 未实现 claim/recovery/Web 后台/CORS（后续）。
- [ ] 报告文件、命令、测试数、剩余问题、下一步（部署/隐私 SOP）。

---

## 9. 禁止

- 不修改 iOS/docs/README/project.yml；不提交 git；不登录/部署；不写真实 secret。
- 不删除/跳过测试。
- 不把 R2 桶设为公开；不在日志/错误中输出照片/健康正文/完整 key。
- 不把 `account_id` 从请求体/query 读取。

---

> **后续状态（2026-12-07，分支 `fix/today-entry-and-api`）**：本文中「不提交 git / 当前状态」均为当时范围声明。
> `server/` 现已入库（`b4a8cb4`），`npm test` **169/169 通过**、`npm run typecheck` 通过；尚未部署到 Cloudflare，staging secrets 待人工写入。
> 客户端与云同步的遗留问题见 `docs/已知问题.md`。
