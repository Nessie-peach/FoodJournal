/** /v1/me：设备 key 与 client key 都可读，只返回自己的账户/前缀/scope，不返回完整 key。 */
import { Hono } from 'hono';
import { requireAuth } from '../auth';
import { getAccount, getClientById, getDeviceById } from '../db';
import type { AppEnv } from '../env';
import { APIError } from '../errors';
import { isoOrNull, toIso } from '../util/time';

export const meRoutes = new Hono<AppEnv>();

meRoutes.get('/me', requireAuth, async (c) => {
  const principal = c.get('principal');
  const account = await getAccount(c.env.DB, principal.accountId);
  if (!account) throw APIError.unauthorized('account is no longer available');

  if (principal.type === 'device') {
    const device = await getDeviceById(c.env.DB, principal.accountId, principal.id);
    if (!device) throw APIError.unauthorized();
    return c.json({
      account: { id: account.id, type: account.type, createdAt: toIso(account.created_at_ms) },
      principal: {
        type: 'device',
        id: device.id,
        keyPrefix: device.token_prefix,
        name: device.name,
        platform: device.platform,
        appVersion: device.app_version,
        createdAt: toIso(device.created_at_ms),
        lastSeenAt: isoOrNull(device.last_seen_at_ms),
      },
      scopes: principal.scopes,
    });
  }

  const client = await getClientById(c.env.DB, principal.accountId, principal.id);
  if (!client) throw APIError.unauthorized();
  return c.json({
    account: { id: account.id, type: account.type, createdAt: toIso(account.created_at_ms) },
    principal: {
      type: 'client',
      id: client.id,
      keyPrefix: client.token_prefix,
      name: client.name,
      createdAt: toIso(client.created_at_ms),
      lastUsedAt: isoOrNull(client.last_used_at_ms),
    },
    scopes: principal.scopes,
  });
});
