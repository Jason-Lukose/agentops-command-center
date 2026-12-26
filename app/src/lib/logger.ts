import { AsyncLocalStorage } from "node:async_hooks";

// One JSON object per line on stdout. LogFields is a closed list on purpose:
// there is no field for a prompt, a run input, or a model response, so logging
// one is a type error rather than a review comment.

type Level = "info" | "warn" | "error";

interface LogContext {
  requestId?: string;
  runId?: string;
  stepId?: string;
}

interface LogFields extends LogContext {
  method?: string;
  path?: string;
  status?: string | number;
  durationMs?: number;
  stepType?: string;
  position?: number;
  attempt?: number;
  signal?: string;
  problems?: string[];
  err?: unknown;
}

const context = new AsyncLocalStorage<LogContext>();

/** Adds IDs to every log line written while fn runs, including async work. */
export function withLogContext<T>(fields: LogContext, fn: () => T): T {
  return context.run({ ...context.getStore(), ...fields }, fn);
}

export function currentRequestId(): string | undefined {
  return context.getStore()?.requestId;
}

/** Secret values from the environment, replaced wherever they appear in a line. */
function secretValues(): string[] {
  const values = [process.env.LLM_API_KEY];
  for (const url of [process.env.DATABASE_URL, process.env.REDIS_URL]) {
    try {
      const { password } = new URL(url ?? "");
      values.push(password, decodeURIComponent(password));
    } catch {
      // Not a URL, so there is no password to find.
    }
  }
  return values.filter((value): value is string => Boolean(value));
}

function describeError(err: unknown) {
  if (!(err instanceof Error)) return { name: "NonError" };
  const code = (err as { code?: unknown }).code;
  let message: string | undefined = err.message;
  // Prisma puts the full query arguments in its message, and the reason last.
  if (err.name.startsWith("Prisma")) message = message.trim().split("\n").pop();
  // JSON.parse quotes the text it could not read, which may be model output.
  if (err instanceof SyntaxError) message = undefined;
  const stack = err.stack
    ?.split("\n")
    .filter((line) => /^\s+at /.test(line))
    .slice(0, 8)
    .map((line) => line.trim());
  return { name: err.name, code, message, stack };
}

export function formatLog(level: Level, msg: string, { err, ...fields }: LogFields = {}): string {
  let line = JSON.stringify({
    time: new Date().toISOString(),
    level,
    msg,
    ...context.getStore(),
    ...fields,
    ...(err !== undefined ? { err: describeError(err) } : {}),
  });
  for (const secret of secretValues()) {
    line = line.replaceAll(JSON.stringify(secret).slice(1, -1), "[redacted]");
  }
  return line;
}

function write(level: Level) {
  return (msg: string, fields?: LogFields) => void process.stdout.write(formatLog(level, msg, fields) + "\n");
}

export const log = { info: write("info"), warn: write("warn"), error: write("error") };
