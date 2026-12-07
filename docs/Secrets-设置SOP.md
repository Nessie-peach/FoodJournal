# Secrets 手动设置 SOP（staging / production）

> 适用：FoodJournal Cloud API 的 `REGISTRATION_TOKEN` 与 `API_KEY_PEPPER`
> 原则：密钥只经过你的终端和密码管理器；不进入 git、README、聊天或 shell 历史。

## 0. 前置检查

**1）网络/VPN 可用**

```bash
curl -I --max-time 10 https://www.cloudflare.com
```

返回 `HTTP/2 200` 再继续。中国大陆直连 `*.workers.dev` 会被 DNS 污染 + SNI 阻断；wrangler 访问 `api.cloudflare.com` 也依赖稳定网络。

**2）已登录，且凭据在项目内**

```bash
cd <repo-root>/server
XDG_CONFIG_HOME="$PWD/.wrangler-home" npx wrangler whoami
```

应显示 `you@example.com` 与 Account ID `<cloudflare-account-id>`。凭据存放在 `server/.wrangler-home/`（已 gitignore），与自动化流程共用。

**3）Worker 已存在**

`wrangler secret put` 要求目标 Worker 已部署：

| 环境 | Worker | 状态 |
|---|---|---|
| staging | `foodjournal-api-staging` | 已部署 |
| production | `foodjournal-api` | 未部署；先执行 `npm run deploy:production` |

## 1. 生成随机值

每个环境需要两个**独立**值，共 4 个；staging 与 production 不要复用。

```bash
openssl rand -base64 48   # REGISTRATION_TOKEN (staging)
openssl rand -base64 48   # API_KEY_PEPPER     (staging)
openssl rand -base64 48   # REGISTRATION_TOKEN (production)
openssl rand -base64 48   # API_KEY_PEPPER     (production)
```

- 立即存入密码管理器，标注「环境 + 名称」。
- `REGISTRATION_TOKEN` 之后要填进 App 设置页；`API_KEY_PEPPER` 不需要给 App。
- **不要**用 `echo ... | wrangler secret put`，避免值进入 shell 历史或进程列表。

## 2. 写入 staging

```bash
cd <repo-root>/server

XDG_CONFIG_HOME="$PWD/.wrangler-home" npx wrangler secret put REGISTRATION_TOKEN --env staging
# 出现 "Enter a secret value:" 时粘贴 staging 的 REGISTRATION_TOKEN，回车

XDG_CONFIG_HOME="$PWD/.wrangler-home" npx wrangler secret put API_KEY_PEPPER --env staging
# 粘贴 staging 的 API_KEY_PEPPER，回车
```

成功时输出类似：

```text
✨ Success! Uploaded secret REGISTRATION_TOKEN
```

## 3. 验证

```bash
XDG_CONFIG_HOME="$PWD/.wrangler-home" npx wrangler secret list --env staging
```

应看到两个名称（值不会显示）：

```json
[
  { "name": "REGISTRATION_TOKEN", "type": "secret_text" },
  { "name": "API_KEY_PEPPER", "type": "secret_text" }
]
```

也可在 Dashboard → Workers & Pages → `foodjournal-api-staging` → Settings → Variables and Secrets 查看。

## 4. 写入 production（部署 production Worker 之后）

```bash
XDG_CONFIG_HOME="$PWD/.wrangler-home" npx wrangler secret put REGISTRATION_TOKEN --env production
XDG_CONFIG_HOME="$PWD/.wrangler-home" npx wrangler secret put API_KEY_PEPPER --env production
XDG_CONFIG_HOME="$PWD/.wrangler-home" npx wrangler secret list --env production
```

## 5. 常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| `fetch failed` / 超时 | VPN 或网络不稳定 | 恢复网络后重试；已成功的 put 不要重复执行 |
| `Worker not found` | 该环境 Worker 尚未部署 | 先 `npm run deploy:<env>`，再 put |
| 提示空值 | 未粘贴或剪贴板为空 | 重新执行 put，确认剪贴板内容 |
| 值写错 | 粘贴了另一环境的值 | 重新 put 覆盖；pepper 写错会使旧 key 全部失效 |
| `Authentication error` | 登录过期 | 带 `XDG_CONFIG_HOME` 重新 `wrangler login` |

## 6. 轮换与回滚

- `REGISTRATION_TOKEN` 可直接覆盖轮换；旧值立即失效，App 中需要更新。
- `API_KEY_PEPPER` 轮换会使所有已注册设备/client key 失效，需要重新注册或轮换 key；不要在无备份时随意轮换。
- 回滚：重新 put 回密码管理器中的旧值。
- 删除：`wrangler secret delete <NAME> --env <env>`。

## 7. 绝对不要

- 不要把值写进 `.dev.vars`、`wrangler.toml`、README、脚本、git、聊天或 issue。
- 不要把 `.wrangler-home/`、`.dev.vars`、`.env` 提交 git。
- 不要把 production 与 staging 的 secret 混用。
