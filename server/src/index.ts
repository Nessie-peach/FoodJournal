/** Worker 入口：Hono app + 统一错误处理（错误响应不包含 key/body/堆栈）。 */
import { Hono } from 'hono';
import type { AppEnv, Env } from './env';
import { APIError, errorBody } from './errors';
import { newId } from './ids';
import { apiRoutes } from './router';
import { API_VERSION, SCHEMA_VERSION } from './version';

const app = new Hono<AppEnv>();

app.use('*', async (c, next) => {
  const requestId = c.req.header('X-Request-Id') ?? newId();
  c.set('requestId', requestId);
  c.header('X-Request-Id', requestId);
  c.header('X-Content-Type-Options', 'nosniff');
  c.header('Referrer-Policy', 'no-referrer');
  await next();
});

app.get('/', (c) =>
  c.json({ service: 'foodjournal-api', apiVersion: API_VERSION, schemaVersion: SCHEMA_VERSION, health: '/v1/health' }),
);

app.route('/v1', apiRoutes);

app.notFound((c) => c.json({ code: 'not_found', message: 'no such endpoint', requestId: c.get('requestId') }, 404));

app.onError((error, c) => {
  const requestId = c.get('requestId') ?? newId();
  if (error instanceof APIError) {
    for (const [name, value] of Object.entries(error.headers)) c.header(name, value);
    return c.json(errorBody(error, requestId), error.status as 400);
  }

  // 只记录路由与错误类型，不记录请求体/健康值/令牌。
  console.error(
    JSON.stringify({
      level: 'error',
      requestId,
      route: new URL(c.req.url).pathname,
      method: c.req.method,
      error: error instanceof Error ? error.name : 'UnknownError',
    }),
  );
  return c.json({ code: 'internal_error', message: 'internal server error', requestId }, 500);
});

export default {
  fetch: app.fetch,
} satisfies ExportedHandler<Env>;
