/** ID 与 API key 生成。key 只在创建时返回一次，DB 只存哈希。 */

const KEY_BYTES = 32;
/** 展示前缀长度：`fjdev_` + 4 字符（与文档示例 `fjdev_ab12` 一致）。 */
const DISPLAY_PREFIX_CHARS = 10;

export const DEVICE_KEY_PREFIX = 'fjdev_';
export const CLIENT_KEY_PREFIX = 'fjread_';

export function toBase64Url(bytes: Uint8Array): string {
  let binary = '';
  for (let i = 0; i < bytes.length; i += 1) {
    binary += String.fromCharCode(bytes[i] as number);
  }
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

export function randomBytes(byteLength: number = KEY_BYTES): Uint8Array {
  const bytes = new Uint8Array(byteLength);
  crypto.getRandomValues(bytes);
  return bytes;
}

export function generateDeviceKey(): string {
  return `${DEVICE_KEY_PREFIX}${toBase64Url(randomBytes())}`;
}

export function generateClientKey(): string {
  return `${CLIENT_KEY_PREFIX}${toBase64Url(randomBytes())}`;
}

/** 仅用于展示的前缀（绝不用于鉴权）。 */
export function tokenPrefix(key: string): string {
  return key.slice(0, DISPLAY_PREFIX_CHARS);
}

export function newId(): string {
  return crypto.randomUUID();
}
