/** /v1 路由挂载。Sprint 2B 的 push/read/照片端点加在这里。 */
import { Hono } from 'hono';
import type { AppEnv } from './env';
import { accountRoutes } from './routes/account';
import { clientRoutes } from './routes/clients';
import { deviceRoutes } from './routes/devices';
import { exportRoutes } from './routes/export';
import { healthRoutes } from './routes/health';
import { meRoutes } from './routes/me';
import { photoRoutes } from './routes/photos';
import { readRoutes } from './routes/read';
import { syncRoutes } from './routes/sync';

export const apiRoutes = new Hono<AppEnv>();

apiRoutes.route('/', healthRoutes);
apiRoutes.route('/', deviceRoutes);
apiRoutes.route('/', clientRoutes);
apiRoutes.route('/', meRoutes);
apiRoutes.route('/', syncRoutes);
apiRoutes.route('/', photoRoutes);
apiRoutes.route('/', readRoutes);
apiRoutes.route('/', exportRoutes);
apiRoutes.route('/', accountRoutes);

apiRoutes.notFound((c) =>
  c.json({ code: 'not_found', message: 'no such endpoint', requestId: c.get('requestId') }, 404),
);
