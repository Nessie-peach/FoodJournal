# Sprint 2B2A 交接文档：照片 R2 上传/读取/删除

> 交接对象：coding subagent
> 子代理模型：`deepseek/deepseek-flash`，effort = `max`
> 仓库：`<repo-root>`
> 当前状态：Sprint 2A + 2B1 完成，`server/` **83 tests / 0 failures**；push 已可用；photos 表已建但 2B1 未写入。
> 本 Sprint 只做照片二进制与 `photos` 表；读取列表/导出/账户删除留 2B2B。
> 不登录/部署 Cloudflare；不提交 git；不修改 iOS/docs/README/root project.yml。

---

## 1. 目标

1. `PUT /v1/meals/{id}/photos/{index}`：设备 key + `sync:write`，上传/替换照片到 R2。
2. `GET /v1/meals/{id}/photos/{index}`：设备 key 或只读 client key（`read:photos`），返回二进制。
3. `DELETE /v1/meals/{id}/photos/{index}`：设备 key + `sync:write`，删除 D1 行 + R2 对象。
4. 校验：账户归属、餐食未删除、index 0–4、JPEG/PNG、≤5MB、SHA-256。
5. R2 key 私有、sha256 命名；替换/删除清理旧对象。
6. 测试：新增 `server/test/photos.test.ts`，覆盖鉴权/账户隔离/大小/类型/index/替换/删除/幂等。
7. 更新 `server/README.md` 与 `openapi.yaml`（不含真实 key）。

### 不做

- 不做列表/导出/体重/小记/建议/健康快照读取（2B2B）。
- 不做 `DELETE /v1/account`、claim/recovery。
- 不做客户端照片压缩（iOS 已做）。
- 不登录/部署；不改 iOS/docs；不提交 git。

---

## 2. 现有代码

```text
server/src/
├── router.ts         # 加 photoRoutes
├── auth.ts           # requireAuth / requireDevice / requireScope
├── db.ts             # 可加 photo 查询
├── env.ts            # PHOTOS: R2Bucket; MAX_PHOTO_BYTES
├── errors.ts
├── routes/sync.ts    # 2B1 push
├── sync/store.ts     # 2B1 planMeals（photos 目前忽略）
└── routes/...        # 新增 photos.ts
server/migrations/0001_init.sql  # photos 表已存在
server/test/helpers.ts
```

`env.PHOTOS` 是 R2 binding；本地测试使用 Miniflare R2。

---

## 3. 端点规格

### 3.1 PUT `/v1/meals/{id}/photos/{index}`

- 鉴权：设备 key + `sync:write`；client key 403。
- 查找 `meals`：`account_id = principal.accountId AND id = ? AND deleted_at_ms IS NULL`，不存在 → 404。
- `index` 整数 0–4；非法 → 422。
- Header：`Content-Type: image/jpeg` 或 `image/png`；其他 415。
- Body：原始二进制，≤ `MAX_PHOTO_BYTES`（默认 5MB）；空/超限 413/422。
- 可选 Header `X-Content-SHA256`：若提供，必须等于服务端计算的 SHA-256；不匹配 422。
- 计算 SHA-256 hex；扩展名 `.jpg` / `.png`。
- R2 key：`{account_id}/meals/{meal_id}/{index}/{sha256}.{ext}`。
- 若已有同 index 行：
  - 相同 sha256：幂等返回 200，不重复写 R2。
  - 不同：先写新 R2 对象，D1 upsert，成功后删旧 R2 key。
- D1 `photos` 行：`(account_id,meal_id,idx)` upsert，写 `r2_key/content_type/size_bytes/sha256/created_at_ms`。
- 响应：
  ```json
  {"mealId":"UUID","index":0,"contentType":"image/jpeg","sizeBytes":182344,"sha256":"hex"}
  ```
- 失败时不留新 R2 孤儿（D1 失败则尝试删除新 key）。

### 3.2 GET `/v1/meals/{id}/photos/{index}`

- 设备 key：账户归属即可（`read:self` 或 `read:photos`）。
- client key：必须有 `read:photos`。
- 查找餐食（未删除）+ `photos` 行；不存在 → 404。
- 从 R2 取对象；不存在 → 404（D1 行存在但 R2 缺失视为数据不一致，记录日志但不泄露细节）。
- 响应：原始 bytes；`Content-Type`；`ETag: "<sha256>"`；`Cache-Control: private, max-age=3600`；`Content-Disposition: inline`。
- 不支持 Range（可选）。
- 账户隔离：A 不能读 B 的 meal/photo。

### 3.3 DELETE `/v1/meals/{id}/photos/{index}`

- 设备 key + `sync:write`。
- 账户归属/餐食存在；不存在 → 404（或幂等 204，按现有风格选一种并测试）。
- 删除 D1 行 + R2 key；重复删除幂等。
- 响应 204 或 `{deleted:true}`；文档固定。

### 3.4 与 push 的关系

- 2B1 `planMeals` 忽略 `photos`；本 Sprint 至少保证：
  - PUT 替换同 index 会删除旧 R2；
  - DELETE 删除对应 R2；
  - 餐食 push 时若 `photos` manifest 索引少于现有行（例如从 3 张改为 1 张），**应删除 manifest 之外的旧 D1 行与 R2 对象**；如果实现复杂度高，至少实现 `DELETE` 显式清理并在交接报告注明限制。
- 推荐实现：在 2B1 的 meal plan 中收集 manifest 索引；对不存在的 index 生成 DELETE；收集旧 R2 key 在 `db.batch` 成功后删除。
- 不要删除 manifest 内、等待客户端 PUT 的旧行（客户端随后会覆盖）；可保留同 sha 的行。

---

## 4. 测试（`server/test/photos.test.ts`）

至少：

1. 注册设备；push 一餐（2B1 helper）→ 200。
2. PUT JPEG → 200；D1 `photos` 行正确；R2 对象存在；重复 PUT 相同 sha 幂等。
3. PUT PNG → content-type/扩展名正确。
4. PUT 错 content-type → 415；空 body → 4xx；超 5MB → 413/422；非法 index → 422。
5. PUT 到不存在/已删除/别人账户的 meal → 404。
6. client key 不能 PUT/DELETE → 403。
7. GET：设备 key/read:photos client key 可取；无 scope 403；无 key 401；跨账户 404；R2 内容一致。
8. DELETE：删除 D1 + R2；重复删除幂等；跨账户 404。
9. 替换同 index：旧 R2 key 被删除，新 key 存在，D1 指向新 sha。
10. 账户隔离：A 的 photo 不影响 B。
11. 若实现 manifest 清理：push 少图后旧 index 行/R2 被清理。

- 测试 helper 可用 `env.PHOTOS` 断言 R2；不要打印 key。
- 测试使用固定/占位 token，不写真实 secret。

---

## 5. 命令

```bash
export NODE_HOME="$TMPDIR/node/node-v22.23.4-darwin-arm64"
export PATH="$NODE_HOME/bin:$PATH"
cd <repo-root>/server

npm test
npm run typecheck
npx wrangler d1 migrations apply DB --local
```

- 不 `wrangler login/deploy`；不在仓库创建临时目录（用 `$TMPDIR`）。
- 不改 iOS/docs/README/project.yml；不提交 git。
- 不写真实 key/token。

---

## 6. 验收

- [ ] `npm test` 全绿（报告测试数）。
- [ ] `npm run typecheck` 通过。
- [ ] PUT/GET/DELETE 的鉴权、账户隔离、大小/类型/index 校验有测试。
- [ ] 同 index 替换删除旧 R2；DELETE 删除 R2；无孤儿。
- [ ] client key 只读；设备 key 可写。
- [ ] R2 私有（无公开 URL）；错误不回显 key/照片内容。
- [ ] 未实现列表/导出/账户删除（2B2B）。
- [ ] 报告文件、命令、测试数、剩余问题、下一步 2B2B。

---

## 7. 禁止

- 不修改 iOS、docs、README、project.yml。
- 不提交 git；不登录/部署；不写真实 secret。
- 不删除/跳过测试。
- 不把 R2 桶设为公开。
- 不在日志/错误响应中输出完整 key/照片数据。

---

> **后续状态（2026-12-07，分支 `fix/today-entry-and-api`）**：本文中「不提交 git / 当前状态」均为当时范围声明。
> `server/` 现已入库（`b4a8cb4`），`npm test` **169/169 通过**、`npm run typecheck` 通过；尚未部署到 Cloudflare，staging secrets 待人工写入。
> 客户端与云同步的遗留问题见 `docs/已知问题.md`。
