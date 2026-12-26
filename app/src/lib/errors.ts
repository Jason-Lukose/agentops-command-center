import { NextResponse } from "next/server";
import type { ZodError } from "zod";
import { log, withLogContext } from "./logger";
import type { ErrorCode, ErrorResponse } from "./types";

const STATUS_BY_CODE: Record<ErrorCode, number> = {
  validation_error: 400,
  not_found: 404,
  invalid_state: 409,
  internal_error: 500,
  unavailable: 503,
};

export class ApiError extends Error {
  code: ErrorCode;
  details?: unknown;

  constructor(code: ErrorCode, message: string, details?: unknown) {
    super(message);
    this.code = code;
    this.details = details;
  }
}

export function errorResponse(code: ErrorCode, message: string, details?: unknown) {
  const body: ErrorResponse = { error: { code, message, ...(details !== undefined ? { details } : {}) } };
  return NextResponse.json(body, { status: STATUS_BY_CODE[code] });
}

export function zodErrorResponse(err: ZodError) {
  return errorResponse("validation_error", "Request failed validation", err.flatten());
}

/**
 * Wraps a route handler, converting thrown ApiError into the standard
 * error envelope and any other thrown error into a masked 500. Never
 * leaks internals (stack traces) to the client; logs server-side.
 *
 * Also gives every request an ID: the caller's x-request-id if it is safe to
 * log, otherwise a new one. It is returned, logged, and passed to the worker.
 */
export function withErrorHandling<Args extends unknown[]>(
  handler: (...args: Args) => Promise<Response>,
): (...args: Args) => Promise<Response> {
  return (...args: Args) => {
    const req = args[0] instanceof Request ? args[0] : undefined;
    const incoming = req?.headers.get("x-request-id") ?? "";
    const requestId = /^[\w-]{1,64}$/.test(incoming) ? incoming : crypto.randomUUID();
    const start = Date.now();

    return withLogContext({ requestId }, async () => {
      let response: Response;
      try {
        response = await handler(...args);
      } catch (err) {
        if (err instanceof ApiError) {
          response = errorResponse(err.code, err.message, err.details);
        } else {
          log.error("unhandled error in route handler", { err });
          response = errorResponse("internal_error", "An unexpected error occurred");
        }
      }
      response.headers.set("x-request-id", requestId);
      log.info("request finished", {
        method: req?.method,
        path: req && new URL(req.url).pathname,
        status: response.status,
        durationMs: Date.now() - start,
      });
      return response;
    });
  };
}
