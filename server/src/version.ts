/**
 * API 版本与 schema 版本。
 * schema 变更时必须同步 openapi.yaml 与 /v1/health 的 schemaVersion。
 */
export const API_VERSION = 'v1';
export const SCHEMA_VERSION = 1;
/** App 低于该版本时提示升级（仅信息，服务端不强制拒绝）。 */
export const MIN_APP_VERSION = '1.2';
