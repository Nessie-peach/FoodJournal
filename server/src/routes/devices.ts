/** 设备注册 / 轮换 / 撤销。key 只在响应里出现一次，DB 只存哈希。 */
import { Hono } from 'hono';
import { z } from 'zod';
import {
  constantTimeEqual,
  DEVICE_SCOPES,
  hashToken,
  requireAuth,
  requireDevice,
  requirePepper,
} from '../auth';
import { insertAnonymousAccountWithDevice, revokeDevice, rotateDeviceToken } from '../db';
import type { AppEnv } from '../env';
import { APIError } from '../errors';
import { generateDeviceKey, newId, tokenPrefix } from '../ids';
import { checkRegisterRateLimit, requestIp } from '../rate-limit';
import { nowMs, toIso } from '../util/time';
import { parseJsonBody } from '../validation';

export const deviceRoutes = new Hono<AppEnv>();

const registerSchema = z.object({
  name: z.string().trim().min(1).max(100).optional(),
  platform: z.string().trim().min(1).max(32).optional(),
  appVersion: z.string().trim().min(1).max(32).optional(),
});

deviceRoutes.post('/devices/register', async (c) => {
  const limit = checkRegisterRateLimit(requestIp(c.req.raw.headers));
  if (!limit.allowed) throw APIError.rateLimited(limit.retryAfterSec);

  const expectedToken = c.env.REGISTRATION_TOKEN;
  if (!expectedToken) throw APIError.internal('registration is not configured on this server');

  const providedToken = c.req.header('X-Registration-Token');
  if (!providedToken) throw APIError.unauthorized('registration token required');
  if (!constantTimeEqual(providedToken, expectedToken)) throw APIError.forbidden('invalid registration token');

  const body = await parseJsonBody(c, registerSchema);
  const pepper = requirePepper(c.env);

  const accountId = newId();
  const deviceId = newId();
  const apiKey = generateDeviceKey();
  const apiKeyPrefix = tokenPrefix(apiKey);
  const now = nowMs();

  await insertAnonymousAccountWithDevice(c.env.DB, {
    accountId,
    deviceId,
    tokenHash: await hashToken(pepper, apiKey),
    tokenPrefix: apiKeyPrefix,
    scopes: DEVICE_SCOPES,
    name: body.name ?? null,
    platform: body.platform ?? null,
    appVersion: body.appVersion ?? null,
    nowMs: now,
  });

  c.header('Cache-Control', 'no-store');
  return c.json(
    {
      deviceId,
      accountId,
      apiKey,
      apiKeyPrefix,
      scopes: [...DEVICE_SCOPES],
    },
    201,
  );
});

deviceRoutes.post('/devices/rotate', requireAuth, requireDevice, async (c) => {
  const principal = c.get('principal');
  const apiKey = generateDeviceKey();
  const apiKeyPrefix = tokenPrefix(apiKey);
  const now = nowMs();

  const changes = await rotateDeviceToken(
    c.env.DB,
    principal.id,
    await hashToken(requirePepper(c.env), apiKey),
    apiKeyPrefix,
    now,
  );
  if (changes === 0) throw APIError.unauthorized();

  c.header('Cache-Control', 'no-store');
  return c.json({
    deviceId: principal.id,
    apiKey,
    apiKeyPrefix,
    rotatedAt: toIso(now),
  });
});

deviceRoutes.post('/devices/revoke', requireAuth, requireDevice, async (c) => {
  const principal = c.get('principal');
  const now = nowMs();
  await revokeDevice(c.env.DB, principal.accountId, principal.id, now);
  return c.json({ deviceId: principal.id, revokedAt: toIso(now) });
});
