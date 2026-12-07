import { SELF } from 'cloudflare:test';
import { describe, expect, it } from 'vitest';
import { BASE_URL, readJson } from './helpers';

interface HealthBody {
  status: string;
  schemaVersion: number;
  serverTime: string;
  minAppVersion: string;
}

describe('GET /v1/health', () => {
  it('返回 200 与 schema 元数据', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/health`);
    expect(response.status).toBe(200);
    expect(response.headers.get('content-type')).toContain('application/json');
    expect(response.headers.get('cache-control')).toBe('no-store');

    const body = await readJson<HealthBody>(response);
    expect(body.status).toBe('ok');
    expect(body.schemaVersion).toBe(1);
    expect(body.minAppVersion).toBe('1.2');
    expect(Number.isNaN(Date.parse(body.serverTime))).toBe(false);
  });

  it('只返回健康字段，不含用户数据或 secret', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/health`);
    const text = await response.text();
    const body = JSON.parse(text) as Record<string, unknown>;
    expect(Object.keys(body).sort()).toEqual(['minAppVersion', 'schemaVersion', 'serverTime', 'status']);

    for (const forbidden of [
      'accountId',
      'deviceId',
      'apiKey',
      'token',
      'REGISTRATION_TOKEN',
      'API_KEY_PEPPER',
      'fjdev_',
      'fjread_',
    ]) {
      expect(text).not.toContain(forbidden);
    }
  });

  it('不需要鉴权', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/health`, { headers: { Authorization: 'Bearer nonsense' } });
    expect(response.status).toBe(200);
  });

  it('未知 /v1 端点返回 404 错误信封', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/does-not-exist`);
    expect(response.status).toBe(404);
    const body = await readJson<{ code: string; message: string; requestId?: string }>(response);
    expect(body.code).toBe('not_found');
    expect(body.requestId).toBeTruthy();
  });

  it('带 X-Request-Id 时原样回传', async () => {
    const response = await SELF.fetch(`${BASE_URL}/v1/health`, { headers: { 'X-Request-Id': 'req-123' } });
    expect(response.headers.get('x-request-id')).toBe('req-123');
  });
});
