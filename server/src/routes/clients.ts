/** 只读 client key：创建/列出/撤销。client key 不能创建设备、不能 rotate。 */
import { Hono } from 'hono';
import { z } from 'zod';
import { hashToken, isReadScope, READ_SCOPES, requireAuth, requireDevice, requirePepper, requireScope } from '../auth';
import { insertClient, listClients, revokeClient, type ClientRow } from '../db';
import type { AppEnv } from '../env';
import { APIError } from '../errors';
import { generateClientKey, newId, tokenPrefix } from '../ids';
import { isoOrNull, nowMs, toIso } from '../util/time';
import { parseJsonBody } from '../validation';

export const clientRoutes = new Hono<AppEnv>();

const createClientSchema = z.object({
  name: z.string().trim().min(1).max(100),
  scopes: z.array(z.string().min(1).max(40)).min(1).max(READ_SCOPES.length).optional(),
});

function toClientDto(row: ClientRow) {
  return {
    id: row.id,
    name: row.name,
    keyPrefix: row.token_prefix,
    scopes: JSON.parse(row.scopes) as string[],
    createdAt: toIso(row.created_at_ms),
    lastUsedAt: isoOrNull(row.last_used_at_ms),
    revokedAt: isoOrNull(row.revoked_at_ms),
  };
}

clientRoutes.post('/clients', requireAuth, requireDevice, requireScope('clients:manage'), async (c) => {
  const principal = c.get('principal');
  const body = await parseJsonBody(c, createClientSchema);
  const requested = body.scopes ?? [...READ_SCOPES];

  const unsupported = requested.filter((scope) => !isReadScope(scope));
  if (unsupported.length > 0) {
    throw APIError.validationFailed(
      `client keys are read-only; unsupported scope: ${unsupported.join(', ')}; allowed: ${READ_SCOPES.join(', ')}`,
    );
  }
  const scopes = [...new Set(requested)];

  const clientId = newId();
  const apiKey = generateClientKey();
  const apiKeyPrefix = tokenPrefix(apiKey);
  const now = nowMs();

  await insertClient(c.env.DB, {
    clientId,
    accountId: principal.accountId,
    name: body.name,
    tokenHash: await hashToken(requirePepper(c.env), apiKey),
    tokenPrefix: apiKeyPrefix,
    scopes,
    nowMs: now,
  });

  c.header('Cache-Control', 'no-store');
  return c.json(
    {
      clientId,
      name: body.name,
      apiKey,
      apiKeyPrefix,
      scopes,
      createdAt: toIso(now),
    },
    201,
  );
});

clientRoutes.get('/clients', requireAuth, requireDevice, requireScope('clients:manage'), async (c) => {
  const principal = c.get('principal');
  const includeRevoked = c.req.query('includeRevoked') === 'true';
  const rows = await listClients(c.env.DB, principal.accountId, includeRevoked);
  return c.json({ clients: rows.map(toClientDto) });
});

clientRoutes.delete('/clients/:id', requireAuth, requireDevice, requireScope('clients:manage'), async (c) => {
  const principal = c.get('principal');
  const clientId = c.req.param('id');
  const row = await revokeClient(c.env.DB, principal.accountId, clientId, nowMs());
  if (!row) throw APIError.notFound('client not found');
  return c.json({ clientId: row.id, revokedAt: isoOrNull(row.revoked_at_ms) });
});
