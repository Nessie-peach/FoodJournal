/** 统一 APIError 与错误响应体（与 iOS `CloudErrorBody` 一致：{ code, message, requestId }）。 */

export type ErrorCode =
  | 'bad_request'
  | 'unauthorized'
  | 'forbidden'
  | 'not_found'
  | 'conflict'
  | 'unsupported_media_type'
  | 'payload_too_large'
  | 'validation_failed'
  | 'rate_limited'
  | 'internal_error'
  | 'not_implemented';

export interface ApiErrorBody {
  code: ErrorCode;
  message: string;
  requestId?: string;
}

export class APIError extends Error {
  readonly status: number;
  readonly code: ErrorCode;
  readonly headers: Record<string, string>;

  constructor(status: number, code: ErrorCode, message: string, headers: Record<string, string> = {}) {
    super(message);
    this.name = 'APIError';
    this.status = status;
    this.code = code;
    this.headers = headers;
  }

  static badRequest(message = 'malformed request'): APIError {
    return new APIError(400, 'bad_request', message);
  }

  static unauthorized(message = 'missing or invalid API key'): APIError {
    return new APIError(401, 'unauthorized', message, { 'WWW-Authenticate': 'Bearer' });
  }

  static forbidden(message = 'insufficient permissions'): APIError {
    return new APIError(403, 'forbidden', message);
  }

  static notFound(message = 'resource not found'): APIError {
    return new APIError(404, 'not_found', message);
  }

  static validationFailed(message = 'request validation failed'): APIError {
    return new APIError(422, 'validation_failed', message);
  }

  static unsupportedMediaType(message = 'unsupported media type'): APIError {
    return new APIError(415, 'unsupported_media_type', message);
  }

  static payloadTooLarge(message = 'request body exceeds the allowed size'): APIError {
    return new APIError(413, 'payload_too_large', message);
  }

  static rateLimited(retryAfterSeconds: number): APIError {
    return new APIError(429, 'rate_limited', 'too many requests', {
      'Retry-After': String(Math.max(1, Math.ceil(retryAfterSeconds))),
    });
  }

  static internal(message = 'internal server error'): APIError {
    return new APIError(500, 'internal_error', message);
  }
}

export function errorBody(error: APIError, requestId?: string): ApiErrorBody {
  return requestId ? { code: error.code, message: error.message, requestId } : { code: error.code, message: error.message };
}
