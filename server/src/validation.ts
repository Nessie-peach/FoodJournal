/** 请求体 JSON + Zod 校验。错误信息只包含字段路径与约束，不回显字段值。 */
import type { Context } from 'hono';
import type { ZodError, ZodType } from 'zod';
import { APIError } from './errors';

/** 字段级错误摘要：只有路径与约束，绝不含字段值。 */
export function formatIssues(error: ZodError): string {
  return error.issues
    .map((issue) => {
      const path = issue.path.length > 0 ? issue.path.map(String).join('.') : 'body';
      return `${path}: ${issue.message}`;
    })
    .join('; ');
}

function validate<T>(raw: unknown, schema: ZodType<T>): T {
  const result = schema.safeParse(raw);
  if (!result.success) throw APIError.validationFailed(formatIssues(result.error));
  return result.data;
}

export async function parseJsonBody<T>(c: Context, schema: ZodType<T>): Promise<T> {
  let raw: unknown;
  try {
    raw = await c.req.json();
  } catch {
    throw APIError.badRequest('request body must be valid JSON');
  }
  return validate(raw, schema);
}

/**
 * 带体积上限的 JSON 解析（push 批次 ≤5MB）。
 * 先看 Content-Length，再按实际 UTF-8 字节数兜底；超限一律 413，且不回显正文。
 */
export async function parseJsonBodyLimited<T>(
  c: Context,
  schema: ZodType<T>,
  maxBytes: number,
): Promise<T> {
  const declared = Number(c.req.header('Content-Length') ?? '');
  if (Number.isFinite(declared) && declared > maxBytes) throw APIError.payloadTooLarge();

  let text: string;
  try {
    text = await c.req.text();
  } catch {
    throw APIError.badRequest('request body could not be read');
  }
  if (new TextEncoder().encode(text).byteLength > maxBytes) throw APIError.payloadTooLarge();

  let raw: unknown;
  try {
    raw = JSON.parse(text) as unknown;
  } catch {
    throw APIError.badRequest('request body must be valid JSON');
  }
  return validate(raw, schema);
}
