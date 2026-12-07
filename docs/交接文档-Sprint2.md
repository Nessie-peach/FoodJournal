# Sprint 2A 交接文档：Cloudflare Worker 本地骨架、D1 schema 与匿名设备身份

## 0. 验收结果（2026-10-28）

**Sprint 2A 已完成并通过独立复核**：

- `npm test`：**44 tests / 0 failures**（health 5、auth 10、devices 13、clients 11、isolation 5）。
- `npm run typecheck`：通过。
- `wrangler d1 migrations apply DB --local`：26 commands 成功；`GET /v1/health` 200、register 201、`/v1/me` 200、无 key 401。
- 依赖偏离：`@cloudflare/vitest-pool-workers` 已废弃，改用官方 `@cloudflare/vitest-plugin`；`server/.npmrc` 保留 `legacy-peer-deps=true`。
- 未登录/部署 Cloudflare；交接时未提交 git（`server/` 现已入库，见 `b4a8cb4`）；`server/.dev.vars` 为本地占位值且 gitignore。
- **Sprint 2B 拆分为 2B1（元数据 push）与 2B2（照片/读取/导出）**，2B1 见 `docs/交接文档-Sprint2B1.md`。


> 交接对象：coding subagent
> 子代理模型：`deepseek/deepseek-flash`，effort = `max`
> 仓库：`<repo-root>`
> 基线：`main` @ `05c896c`（Sprint 1 代码已在工作区，未提交）
> 本会话只做规划/审查；本 Sprint 只做**本地** server 骨架，不登录 Cloudflare、不部署。
> 关联：`docs/下一阶段工作计划.md` §5/§6/§10/§13、`docs/人工操作SOP.md`

---

## 0. 当前状态（接手前必读）

- iOS Sprint 1 已完成：`xcodebuild test` **331 单元测试 + 1 UI 测试全部通过**（交接时点为 292，已更新为当前真值）。
- `server/` 目录尚不存在；本 Sprint 创建 TypeScript Worker 工程。
- 本机没有系统 Node/npm；已下载到：
  ```text
  $TMPDIR/node/node-v22.23.4-darwin-arm64/bin/node
  $TMPDIR/node/node-v22.23.4-darwin-arm64/bin/npm
  ```
  使用前：
  ```bash
  export NODE_HOME="$TMPDIR/node/node-v22.23.4-darwin-arm64"
  export PATH="$NODE_HOME/bin:$PATH"
  node -v   # v22.23.4
  npm -v    # 10.9.9
  ```
- 不需要 `wrangler login`；本地 D1/R2 用 `--local`。不要执行生产部署。
- 根 `.gitignore` 需要新增 server 临时/密钥条目（见 §6）。

---

## 1. 本 Sprint 范围

### 1.1 要做

1. 创建 `server/` TypeScript Worker 工程（Hono + Zod + Vitest）。
2. `wrangler.toml` + 本地 D1/R2 绑定；不填真实 secret。
3. D1 migration：全部业务表 + 账户/设备/client/幂等批次（以 `docs/下一阶段工作计划.md` §5.2 为准）。
4. 身份与鉴权：
   - `GET /v1/health`
   - `POST /v1/devices/register`（`X-Registration-Token`）
   - `POST /v1/devices/rotate`
   - `POST /v1/devices/revoke`
   - `GET /v1/me`
   - `POST /v1/clients`（设备 key 创建只读 client key）
   - `GET /v1/clients`
   - `DELETE /v1/clients/{id}`
5. 设备 key/client key 哈希、scope、账户隔离、基础限流。
6. 测试：health/register/auth/scope/rotate/revoke/跨账户；本地 D1。
7. 文档：`server/README.md` 写本地开发/测试/部署前的环境变量说明（不含真实值）。

### 1.2 不做

- 不实现 `/v1/sync/push`、照片上传、读取业务数据接口（Sprint 2B）。
- 不实现用户登录/claim（Sprint 3/后续）。
- 不登录 Cloudflare、不创建远程 D1/R2、不部署、不设置生产 Secret。
- 不修改 iOS 代码、`docs/`、`README.md`、`project.yml`。
- 不提交 git。
- 不引入不必要的框架/重量级依赖；只用 Hono/Zod/TypeScript/Wrangler/Vitest。

---

## 2. 目录与文件

```text
server/
├── package.json
├── tsconfig.json
├── wrangler.toml
├── .dev.vars.example
├── .gitignore                  # 可选：server 局部忽略
├── README.md
├── migrations/
│   └── 0001_init.sql
├── src/
│   ├── index.ts                # Worker entry / Hono app
│   ├── env.ts                  # Env 类型（DB/PHOTOS/REGISTRATION_TOKEN/API_KEY_PEPPER）
│   ├── auth.ts                 # 设备/client key 生成、哈希、鉴权中间件
│   ├── router.ts               # 路由挂载
│   ├── routes/
│   │   ├── health.ts
│   │   ├── devices.ts
│   │   ├── clients.ts
│   │   └── me.ts
│   ├── db.ts                   # D1 helpers / account-scoped queries
│   ├── ids.ts                  # UUID/随机 key
│   ├── errors.ts               # APIError / JSON error response
│   └── util/time.ts
├── test/
│   ├── health.test.ts
│   ├── auth.test.ts
│   └── devices.test.ts
└── openapi.yaml                # 可选；至少记录已实现端点
```

---

## 3. D1 schema

以 `docs/下一阶段工作计划.md` §5.2 的 SQL 为基准，**不要自行删表/改字段名**。必须包含：

- `accounts`（anonymous/user）
- `devices`（token_hash/token_prefix/scopes/recovery_code_hash/revoked_at_ms）
- `api_clients`（只读 key）
- `auth_identities`（未来 claim）
- `meals`、`food_items`、`photos`
- `weights`、`journals`、`advices`
- `health_snapshots`、`workouts`
- `sync_batches`（幂等）
- 索引与 partial unique（journals/business_day、advices/business_day+channel、health_snapshots/date_ms）
- 所有业务表带 `account_id`；时间用 epoch ms；`business_day` 用 `YYYY-MM-DD`。

Sprint 2A 只需要 schema 存在，不需要写业务 push/read 端点；但 migration 必须可 `wrangler d1 migrations apply DB --local`。

---

## 4. 身份与鉴权规格

### 4.1 注册

```http
POST /v1/devices/register
Content-Type: application/json
X-Registration-Token: <REGISTRATION_TOKEN>

{"name":"iPhone","platform":"ios","appVersion":"1.2"}
```

响应（仅一次返回 key）：

```json
{
  "deviceId": "uuid",
  "accountId": "uuid",
  "apiKey": "fjdev_<base64url>",
  "apiKeyPrefix": "fjdev_ab12",
  "scopes": ["sync:write","read:self","clients:manage","account:delete"]
}
```

- 创建 `accounts(type='anonymous')` + `devices`。
- 设备 key：32 字节随机（`crypto.getRandomValues`），base64url，前缀 `fjdev_`。
- 服务端存 `HMAC-SHA256(API_KEY_PEPPER, apiKey)` 的 hex；不存明文。
- 只返回一次；后续只显示前缀。
- `REGISTRATION_TOKEN` 从 `env` 读取；比较用常量时间（简单实现即可）。
- 注册限流：本地内存或简单 IP 计数；生产 WAF 后续。

### 4.2 鉴权中间件

- `Authorization: Bearer <key>`。
- 按前缀区分 `fjdev_`/`fjread_`，查 `devices`/`api_clients`；检查 `revoked_at_ms IS NULL`。
- 设置 `accountId`/`scopes`/`principalType` 到 context；**绝不接受 body/query 的 account_id**。
- 更新 `last_seen_at_ms`（可异步/节流）。
- 401：缺少/无效/撤销；403：scope 不足；404：资源不属于账户（不泄露存在性）。

### 4.3 只读 client key

```http
POST /v1/clients
Authorization: Bearer fjdev_...
{"name":"my-mac","scopes":["read:meals","read:health","read:journal","read:advice","read:photos"]}
```

- 生成 `fjread_<base64url>`；存 HMAC hash；返回一次。
- `GET /v1/clients` 只显示前缀/名称/scope/创建时间。
- `DELETE /v1/clients/{id}` 设置 `revoked_at_ms`。
- client key 不能调用 `/v1/sync/push`（Sprint 2B）或设备管理端点。

### 4.4 rotate / revoke

- `POST /v1/devices/rotate`：新设备 key，旧 key 立即失效；返回一次。
- `POST /v1/devices/revoke`：撤销当前设备；后续 401。
- 不实现恢复码逻辑（P1），可留字段/注释。

### 4.5 `/v1/health`

无需鉴权；返回：
```json
{"status":"ok","schemaVersion":1,"serverTime":"...","minAppVersion":"1.2"}
```
不返回用户数据/环境 secret。

### 4.6 `/v1/me`

设备或 client key 可读；返回账户类型、设备/客户端前缀、scope；不要返回完整 key。

---

## 5. 测试要求

使用 Vitest + `@cloudflare/vitest-pool-workers`（或 Miniflare 等价方案）。至少：

- health 200、schemaVersion、无用户数据。
- register：成功返回 key；DB 只存 hash；同一注册请求不产生明文；缺 token 403/401。
- auth：无/错/撤销 key 401；scope 不足 403。
- clients：设备 key 创建只读 key；client key 不能创建设备/不能 rotate；撤销后 401。
- rotate：旧 key 401、新 key 200。
- 账户隔离：两个账户的 `/v1/me` 只返回自己；资源查询（Sprint 2B 预留）不跨账户。
- 不打印/断言完整 token（测试可用固定 placeholder，但不要写入仓库文档/日志）。
- `npm test` 必须给出实际通过数；如果网络导致 npm install 失败，报告具体错误，不要伪造。

---

## 6. 配置与安全

`server/wrangler.toml`：

```toml
name = "foodjournal-api"
main = "src/index.ts"
compatibility_date = "2026-10-01"

[[d1_databases]]
binding = "DB"
database_name = "foodjournal-db"
database_id = "00000000-0000-0000-0000-000000000000" # 本地占位；生产替换

[[r2_buckets]]
binding = "PHOTOS"
bucket_name = "foodjournal-photos"

[vars]
ENVIRONMENT = "local"
MAX_BATCH_RECORDS = "100"
MAX_PAYLOAD_BYTES = "5242880"
MAX_PHOTO_BYTES = "5242880"
```

- `REGISTRATION_TOKEN`、`API_KEY_PEPPER` 只从 `env`/`.dev.vars` 读取；不要写进 `wrangler.toml`。
- `server/.dev.vars.example` 只放占位符：
  ```text
  REGISTRATION_TOKEN=<local-dev-token>
  API_KEY_PEPPER=<local-dev-pepper>
  ```
- 根 `.gitignore` 增加：
  ```gitignore
  server/node_modules/
  server/.wrangler/
  server/.dev.vars
  server/.env
  ```
- `package-lock.json` 可以提交；`node_modules` 不提交。
- 代码/日志不打印完整 key；错误响应不包含 key/body。

---

## 7. 本地命令

```bash
export NODE_HOME="$TMPDIR/node/node-v22.23.4-darwin-arm64"
export PATH="$NODE_HOME/bin:$PATH"
cd server
npm install
npm test
npx wrangler d1 migrations apply DB --local
npm run dev
```

- `wrangler` 作为 devDependency 安装；不要执行 `wrangler login`/`deploy`。
- 若 `npm install` 需要网络且失败：记录完整错误，保留可编译的源码/package.json，报告阻塞；不要修改全局 npm 配置。
- 本地健康检查：
  ```bash
  curl -s http://127.0.0.1:8787/v1/health
  ```

---

## 8. 验收标准（DoD）

- [ ] `npm test` 通过（给出测试数/0 failures）。
- [ ] `GET /v1/health` 本地 curl 返回 200。
- [ ] register 返回设备 key 一次；D1 只存 hash（用测试断言）。
- [ ] 无 token/错 token/撤销 key → 401；scope 不足 → 403。
- [ ] client key 只读；不能 rotate/创建 client。
- [ ] rotate 后旧 key 立即 401。
- [ ] 两账户隔离；错误响应不泄露存在性/key。
- [ ] `.dev.vars`/node_modules 未入库；`git diff --check` 通过。
- [ ] 没有修改 iOS 代码/docs/README/project.yml；没有 git commit。
- [ ] 报告：文件、命令、测试结果、未完成项、下一步（Sprint 2B push/read）。

---

## 9. 禁止事项

- 不要 `wrangler login`/`deploy`/创建远程 D1/R2/设置生产 secret。
- 不要写真实 REGISTRATION_TOKEN/API_KEY_PEPPER/设备 key。
- 不要修改 iOS 源码或 docs。
- 不要提交 git。
- 不要为了让测试通过而删除/跳过测试。
- 不要实现 Sprint 2B 的 push/read/照片端点（避免范围膨胀）；schema 可以提前建好。

---

## 10. 完成后

返回最终报告；本会话会审查并运行本地测试，然后进入 Sprint 2B（`POST /v1/sync/push`、照片、读取/导出 API）。
