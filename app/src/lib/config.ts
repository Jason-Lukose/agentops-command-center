import { z } from "zod";
import { log } from "./logger";

// Every setting the web and worker processes need, checked once at startup.
// Error messages name the variable and the problem, never the value: a bad
// DATABASE_URL usually contains a password.

type Env = Record<string, string | undefined>;

function url(protocols: string[]) {
  const allowed = protocols.map((p) => `${p}://`).join(" or ");
  return z.string({ error: "is missing" }).refine(
    (value) => {
      try {
        return protocols.includes(new URL(value).protocol.replace(":", ""));
      } catch {
        return false;
      }
    },
    { error: `must be a valid URL starting with ${allowed}` },
  );
}

const required = z.string({ error: "is missing" });

const positiveInteger = z
  .string()
  .regex(/^[1-9]\d{0,5}$/, { error: "must be a whole number from 1 to 999999" })
  .optional();

const port = z
  .string()
  .refine((value) => /^[1-9]\d*$/.test(value) && Number(value) <= 65535, {
    error: "must be a port number from 1 to 65535",
  })
  .optional();

const base = {
  DATABASE_URL: url(["postgresql", "postgres"]),
  REDIS_URL: url(["redis", "rediss"]),
  STEP_TIMEOUT_SECONDS: positiveInteger,
  LLM_MAX_OUTPUT_TOKENS: positiveInteger,
  WORKER_HEALTH_PORT: positiveInteger,
  METRICS_PORT: port,
  RECOVERY_INTERVAL_MS: positiveInteger,
};

const configSchema = z.discriminatedUnion(
  "PROVIDER_MODE",
  [
    z.object({ ...base, PROVIDER_MODE: z.literal("mock") }),
    z.object({
      ...base,
      PROVIDER_MODE: z.literal("live"),
      LLM_BASE_URL: url(["https", "http"]),
      LLM_API_KEY: required,
      LLM_MODEL: required,
    }),
  ],
  { error: 'must be set to "mock" or "live"' },
);

export type AppConfig = z.infer<typeof configSchema>;

export class ConfigError extends Error {
  constructor(readonly problems: string[]) {
    super(`Invalid configuration:\n${problems.map((p) => `  - ${p}`).join("\n")}`);
    this.name = "ConfigError";
  }
}

/** Validates the environment. Throws a ConfigError listing every problem. */
export function parseConfig(env: Env): AppConfig {
  // An empty value (common in Kubernetes manifests) means "not set".
  const present = Object.fromEntries(Object.entries(env).filter(([, value]) => value?.trim()));
  const result = configSchema.safeParse(present);
  if (result.success) return result.data;

  const problems = result.error.issues.map((issue) => `${issue.path.join(".")} ${issue.message}`);
  // With no valid PROVIDER_MODE, zod stops there. Check the rest as well, so
  // an operator sees every problem at once.
  if (result.error.issues.some((issue) => issue.path[0] === "PROVIDER_MODE")) {
    const rest = z.object(base).safeParse(present);
    if (!rest.success) problems.push(...rest.error.issues.map((i) => `${i.path.join(".")} ${i.message}`));
  }
  throw new ConfigError(problems);
}

/** For process startup: logs a clear error and exits if anything is wrong. */
export function validateConfigOrExit(env: Env = process.env): AppConfig {
  try {
    return parseConfig(env);
  } catch (err) {
    log.error("invalid configuration", err instanceof ConfigError ? { problems: err.problems } : { err });
    process.exit(1);
  }
}
