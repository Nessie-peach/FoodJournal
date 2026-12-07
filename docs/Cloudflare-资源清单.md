# Cloudflare 资源清单

> 创建日期：2026-10-28 ｜ 账号：you@example.com's Account
> 本文件只记录非密钥信息；`REGISTRATION_TOKEN` / `API_KEY_PEPPER` / 设备 key 不在此处。

## 账号

| 项 | 值 |
|---|---|
| Account ID | `<cloudflare-account-id>` |
| workers.dev 子域 | `<workers-subdomain>` |
| 区域 | APAC |

## D1

| 环境 | 名称 | database_id |
|---|---|---|
| staging | `foodjournal-db-staging` | `9b2e4019-a677-457f-869b-29150dfc555b` |
| production | `foodjournal-db-production` | `aeef946b-2778-4422-aa4e-209b2fc272a8` |

## R2

| 环境 | 桶名 | 创建时间 | 访问 |
|---|---|---|---|
| staging | `foodjournal-photos-staging` | 2026-10-28T06:58:45Z | 私有，无公开域名 |
| production | `foodjournal-photos-production` | 2026-10-28T06:58:46Z | 私有，无公开域名 |

## Workers

| 环境 | Worker 名 | 预期 URL |
|---|---|---|
| staging | `foodjournal-api-staging` | <https://foodjournal-api-staging.<workers-subdomain>.workers.dev> |
| production | `foodjournal-api` | <https://foodjournal-api.<workers-subdomain>.workers.dev> |

## Secrets（只记录名称）

| 环境 | Secret |
|---|---|
| staging | `REGISTRATION_TOKEN`、`API_KEY_PEPPER` |
| production | `REGISTRATION_TOKEN`、`API_KEY_PEPPER` |

密钥值只存密码管理器与 Cloudflare Secrets；不要写入本文件、git 或聊天。

## 部署状态（2026-10-28）

| 环境 | 状态 | Version ID | D1 迁移 |
|---|---|---|---|
| staging | 已部署 | `b9d7c92c-0eec-4e8d-a537-a37b0332ff1f` | `0001_init.sql` 已应用（26 commands） |
| production | 未部署 | — | — |

- staging URL：<https://foodjournal-api-staging.<workers-subdomain>.workers.dev>
- staging 冒烟（VPN 下）：`/v1/health` 200（`status=ok`、`schemaVersion=1`、`serverTime` 正常）；无 token `/v1/meals` 401。

## 中国大陆可达性（SOP §1.2）

- **直连 `*.workers.dev`：不可达。** DNS 被污染为 `199.59.148.9`；直连 Cloudflare IP `104.16.132.229` 仍在 TLS Client Hello 后被重置（`SSL_ERROR_SYSCALL`）；DoH `cloudflare-dns.com` 同样不可达。
- **VPN 下：可达**，health 200。
- 结论：按 SOP **暂停 production 部署**，待决定自定义域名、代理方案或更换云厂商。

## 待办

- staging secrets：`REGISTRATION_TOKEN`、`API_KEY_PEPPER`（用户本地写入，尚未完成）。
- 设备注册冒烟（需要 `REGISTRATION_TOKEN`，可在 App 设置页或 curl 完成）。
- production 决策与部署（受可达性结论影响）。

