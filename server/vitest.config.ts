import { cloudflareTest, readD1Migrations } from '@cloudflare/vitest-plugin';
import { defineConfig } from 'vitest/config';

const migrations = await readD1Migrations('./migrations');

export default defineConfig({
  plugins: [
    cloudflareTest({
      main: './src/index.ts',
      miniflare: {
        compatibilityDate: '2026-10-01',
        d1Databases: ['DB'],
        r2Buckets: ['PHOTOS'],
        bindings: {
          // 仅测试占位值，不是真实密钥。
          REGISTRATION_TOKEN: 'test-registration-token',
          API_KEY_PEPPER: 'test-api-key-pepper',
          ENVIRONMENT: 'test',
          MAX_BATCH_RECORDS: '100',
          MAX_PAYLOAD_BYTES: '5242880',
          MAX_PHOTO_BYTES: '5242880',
          TEST_MIGRATIONS: migrations,
        },
      },
    }),
  ],
  test: {
    setupFiles: ['./test/setup.ts'],
  },
});
