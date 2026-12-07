# FoodJournal 云端 API 人工操作 SOP

> 版本：v1.0 ｜ 日期：2026-10-28
> 用途：把必须由你本人完成的登录、授权、域名、密钥、隐私与部署动作集中成一份可执行清单。
> 原则：**不要在聊天、代码、文档或 git 中粘贴真实密钥/令牌/密码**；所有密钥只进 Cloudflare Secrets 或本机 Keychain。

---

## 0. 早上执行顺序（TL;DR）

按顺序做，前 4 步完成前不要部署生产：

1. **确认 Cloudflare 账号/域名/区域**，并从主要使用网络测试 Cloudflare 可达性。
2. **创建 D1 数据库与 R2 私有桶**，记录 ID；不要公开桶。
3. **生成并设置两个 Secret**：`REGISTRATION_TOKEN`、`API_KEY_PEPPER`。
4. **部署 staging/生产 Worker**，跑 `/v1/health` 与注册冒烟。
5. **在 App 设置页注册设备**，保存设备 key；上传一次数据，验证只读 client key。
6. **确认隐私/合规边界**（个人自用 vs 对外服务；中国大陆/跨境）。
7. **设置预算告警/日志/备份**，再开始长期使用。

> 标有 **[阻塞 Phase 2/3]** 的步骤不做，云端链路无法完成；其余可后补。

---

## 1. Cloudflare 账号、域名、区域

### 1.1 账号

- [ ] 登录 Cloudflare Dashboard，确认账号可用。
- [ ] 记录 **Account ID**（Dashboard → Workers & Pages → Account details）。
- [ ] 确认 Workers/D1/R2 是否可用（免费计划即可开始）。
- [ ] 若使用 CI，创建 API Token（权限最小化：Workers Scripts/D1/R2 所需），只放 GitHub Secrets。

### 1.2 域名/区域

- [ ] 是否已有域名并托管在 Cloudflare？有则记录 `api.<domain>`；没有可先用 `<worker>.workers.dev`。
- [ ] 选择 Worker/D1 区域（默认自动；如可配置，优先靠近主要使用地）。
- [ ] **[阻塞 Phase 2/3]** 从主要使用网络（尤其中国大陆）测试 `workers.dev` 与自定义域名可达性：
  ```bash
  curl -i --max-time 15 https://<worker>.workers.dev/v1/health
  curl -i --max-time 15 https://api.<domain>/v1/health
  ```
  若持续超时/被阻断：暂停生产部署，评估国内云（阿里云/腾讯云 + ICP）或香港/新加坡节点。**不要在不可达的网络上投入 Phase 3/4。**

### 1.3 安全设置

- [ ] 开启 Cloudflare 账号 2FA。
- [ ] 限制 API Token 权限与 IP（如可用）。
- [ ] 记录账单/预算告警（见 §8）。

---

## 2. 创建 D1 与 R2

> 需要你已 `wrangler login`；如果只在本地开发，可跳过远程创建，使用 `--local`。

```bash
# 在仓库 server/ 目录
npx wrangler d1 create foodjournal-db
npx wrangler r2 bucket create foodjournal-photos
```

- [ ] 把 D1 输出中的 `database_id` 填入 `server/wrangler.toml` 的 `[[d1_databases]]`。
- [ ] 把 R2 bucket 名填入 `[[r2_buckets]]`。
- [ ] R2 **不要**开启公开访问/自定义公开域名；只允许 Worker binding 读取。
- [ ] 记录 D1 数据库名/ID、R2 bucket 名（不是密钥，可放部署文档）。
- [ ] 生产/预发使用独立 D1/R2，不要混用。

本地开发（无需 Cloudflare 登录）：

```bash
cd server
npx wrangler d1 migrations apply DB --local
npm run dev
```

---

## 3. 生成并设置 Secrets

### 3.1 生成

在本机终端生成随机值（不要发给任何人）：

```bash
openssl rand -base64 48   # REGISTRATION_TOKEN
openssl rand -base64 48   # API_KEY_PEPPER
```

- [ ] 把两个值存入密码管理器。
- [ ] 不要把值写入 `.env`、`wrangler.toml`、README、聊天或 git。
- [ ] `REGISTRATION_TOKEN` 只用于 App 首次注册设备；可轮换。
- [ ] `API_KEY_PEPPER` 用于设备/client key 哈希；轮换会使旧 key 失效（需重新注册/轮换设备）。

### 3.2 设置到 Cloudflare

```bash
cd server
npx wrangler secret put REGISTRATION_TOKEN
npx wrangler secret put API_KEY_PEPPER
```

- [ ] 在 Cloudflare Dashboard 确认两个 Secret 存在（只显示名称，不显示值）。
- [ ] 本地开发用 `server/.dev.vars`（从 `.dev.vars.example` 复制），并确认 `.gitignore` 已忽略。

---

## 4. 部署与冒烟

```bash
cd server
npm ci
npx wrangler d1 migrations apply DB --remote
npx wrangler deploy

# 冒烟
curl -i https://<worker-domain>/v1/health
```

- [ ] `/v1/health` 返回 `status/schemaVersion/serverTime`，不包含用户数据。
- [ ] 自定义域名/DNS 生效（如使用）。
- [ ] 开启 Cloudflare 日志/分析；确认日志不记录请求体/健康值/令牌。
- [ ] 设置回滚方案：保留上一版本 Worker、D1 export、R2 版本控制。

---

## 5. iOS 端注册与验收

### 5.1 安装/签名

- [ ] Xcode 选择自己的 Team；`DEVELOPMENT_TEAM` 与 `project.yml` 一致。
- [ ] 真机开启开发者模式；安装 Debug/Release。
- [ ] 不要删除 App（侧载重装可能清空本地数据）；先备份。

### 5.2 云端设置

- [ ] App → 我的 → 云同步：填写 `https://<worker-domain>`。
- [ ] 填写 `REGISTRATION_TOKEN`（SecureField；存 Keychain）。
- [ ] 点“注册设备”；确认只显示设备 key 前缀，不显示完整 key。
- [ ] 点“立即上传”；确认待上传数归零、无错误。
- [ ] 创建只读 client key；在 Mac/PC 用 curl 读取一条数据。
- [ ] 撤销 client key，确认后续请求 401。
- [ ] 关闭云同步，确认本地功能仍可用。

### 5.3 数据范围核对

- [ ] 云端包含：饮食/营养、健康快照、体重、运动、小记、AI 建议、照片。
- [ ] 云端不包含：Garmin 账号/密码/OAuth token、LLM Key、设备/云端配置、原始 HealthKit 样本。
- [ ] 用 API `/v1/export` 检查没有意外的凭据字段。

---

## 6. 隐私、合规与产品边界

> 这一节不是法律意见；对外提供服务前建议咨询专业人士。

- [ ] 明确用途：个人自用 / 家庭 / 对外提供服务。
- [ ] 若对外：准备隐私政策、用户协议、数据删除/导出说明、联系方式。
- [ ] 健康数据属于敏感个人信息；中国大陆跨境/存储需评估 PIPL、单独同意、数据出境路径。
- [ ] 决定数据保留期：默认账户删除立即硬删 D1/R2，墓碑 30 天。
- [ ] 决定照片是否默认上传；Sprint 1 默认不传照片二进制（`photoUploadEnabled=false`）。
- [ ] 决定是否允许第三方 client key 读取健康数据；默认只读、可撤销。
- [ ] 记录 Cloudflare 作为子处理者/数据存储位置。

---

## 7. 用户绑定（未来）

- [ ] 选择最终登录方式：Sign in with Apple / 邮箱+密码 / 第三方 OAuth / 暂不确定。
- [ ] 在实现前确认账户合并规则（匿名账户 → 用户账户，多个匿名账户是否合并）。
- [ ] 当前代码只预留 `AuthProvider`/claim；未实现登录，不需要现在操作。

---

## 8. 预算、监控与运维

- [ ] Cloudflare 免费额度：Workers 请求、D1 存储/读写、R2 存储/操作；在 Dashboard 设置预算告警。
- [ ] 观察：请求数、5xx、429、D1 大小、R2 存储、Worker CPU 时间。
- [ ] 定期：D1 export 到加密本地存储；R2 版本控制/生命周期。
- [ ] 个人使用通常免费；照片多时关注 R2 存储（约 10GB 免费额度）。
- [ ] 不在日志/分析中采集健康数据正文。

---

## 9. 验收命令

```bash
# health（无需鉴权）
curl -s https://<worker-domain>/v1/health

# 注册设备（REGISTRATION_TOKEN 从密码管理器取，不要写进脚本历史）
curl -s -X POST https://<worker-domain>/v1/devices/register \
  -H 'Content-Type: application/json' \
  -H "X-Registration-Token: $REGISTRATION_TOKEN" \
  -d '{"name":"iPhone","platform":"ios","appVersion":"1.2"}'

# 只读 client key 读取
curl -s -H "Authorization: Bearer $CLIENT_KEY" \
  'https://<worker-domain>/v1/meals?businessDayFrom=2026-10-01&businessDayTo=2026-10-08'

# 全量导出（不含照片二进制）
curl -s -H "Authorization: Bearer $CLIENT_KEY" \
  'https://<worker-domain>/v1/export?includePhotos=false'
```

检查：

- [ ] 无 token → 401；错 token → 401；scope 不足 → 403。
- [ ] 两个账户互查 → 404/403，不泄露存在性。
- [ ] 重复 push 同一 batch → 不重复。
- [ ] 删除记录后 API 不再返回；照片对象删除。
- [ ] 日志无 token/健康值/请求体。

---

## 10. 排障

| 现象 | 检查 |
|---|---|
| 注册 403 | `REGISTRATION_TOKEN` 是否设置/输入正确；限流 |
| 所有请求 401 | 设备 key 是否被撤销/轮换；Keychain 是否保存 |
| 上传 413 | 批次/照片超限；减少 batch/压缩 |
| 429 | 限流；等待或调整配额 |
| 中国大陆超时 | Cloudflare 可达性；DNS/代理；考虑替代云 |
| R2 404 | R2 key/绑定；照片是否上传成功 |
| D1 迁移失败 | `wrangler d1 migrations` 状态；本地/远程是否混用 |
| 数据重复 | batchId 幂等；D1 唯一索引；App outbox 合并 |

---

## 11. 绝对不要做

- 不要把 `REGISTRATION_TOKEN`、`API_KEY_PEPPER`、设备 key、client key 发到聊天/issue/README。
- 不要把 `.dev.vars`、`.env`、`node_modules`、`.wrangler` 提交 git。
- 不要把 R2 桶设为公开。
- 不要在未做隐私/合规评估前把 API 对外提供服务。
- 不要删除唯一备份；侧载重装前先导出。

---

## 12. 当前完成状态（供早上参考）

- **iOS 客户端**：已通过 **331 单元测试 + 1 UI 测试**（交接时点为 292/292）；CloudDTO/Outbox/Client/Coordinator/设置页与 R1/R3/R4/R7/R10/R11/R17/R18/R26/R31/R34 已落地，B-extra（编辑页保存失败不再静默）已修复；代码已提交到本地分支 `fix/today-entry-and-api`（未推送）。仍延后的问题见 `docs/已知问题.md`。
- **Server Sprint 2A/2B1/2B2A/2B2B**：本地 `server/` 已实现并通过 **169/169 测试**：
  - 设备注册/rotate/revoke、只读 client key、scope/账户隔离；
  - `POST /v1/sync/push`（幂等/LWW/父子行替换/自然键/软删除）；
  - 照片 `PUT/GET/DELETE /v1/meals/{id}/photos/{index}`（R2 私有、sha256、5MB）；
  - 只读 meals/weights/journals/advices/health-snapshots/workouts、`GET /v1/export`、`DELETE /v1/account`。
- **未完成/需你操作**：
  - staging secrets：`REGISTRATION_TOKEN`、`API_KEY_PEPPER` 尚未写入（`wrangler secret put --env staging`）；设备注册冒烟待做。
  - production 决策与部署：因中国大陆直连 `*.workers.dev` 被阻断，按 §1.2 暂停。
  - 中国大陆可达性方案（自定义域名/代理/换云）与健康数据跨境/PIPL 评估（见 §1.2、§6）。
  - 最终用户绑定 provider（Sign in with Apple/邮箱/第三方）与 claim 实现（Sprint 3）。
  - iOS 真机 → 本地/远程 Worker 的端到端联调；当前只做了各自单元/集成测试。
  - 生产限流/WAF、监控告警、D1/R2 备份、隐私政策/对外服务边界。
  - 已知技术延后：照片 magic-byte 嗅探、GET Range/If-None-Match、export 分页/流式、删除 tombstone 防复活、iOS R2/externalStorage、Garmin token 刷新串行化。
- 交接文档：`docs/交接文档-Sprint1.md`、`docs/交接文档-Sprint2.md`、`docs/交接文档-Sprint2B1.md`、`docs/交接文档-Sprint2B2A.md`、`docs/交接文档-Sprint2B2B.md`。
- 本 SOP 中的 Cloudflare 登录/创建/部署/域名/密钥设置均需你本人执行；未验证前不要投入生产。
