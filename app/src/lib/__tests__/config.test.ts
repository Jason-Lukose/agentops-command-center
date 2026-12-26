import { describe, it, expect } from "vitest";
import { ConfigError, parseConfig } from "@/lib/config";

const mock = {
  DATABASE_URL: "postgresql://user:hunter2@db:5432/app",
  REDIS_URL: "redis://redis:6379",
  PROVIDER_MODE: "mock",
};
const live = {
  ...mock,
  PROVIDER_MODE: "live",
  LLM_BASE_URL: "https://llm.example.test/v1",
  LLM_API_KEY: "planted-key",
  LLM_MODEL: "m",
};

function problems(env: Record<string, string | undefined>): string[] {
  try {
    parseConfig(env);
  } catch (err) {
    if (err instanceof ConfigError) return err.problems;
    throw err;
  }
  return [];
}

describe("parseConfig (K-04)", () => {
  it("accepts a complete mock and a complete live configuration", () => {
    expect(problems(mock)).toEqual([]);
    expect(problems(live)).toEqual([]);
  });

  it.each(["DATABASE_URL", "REDIS_URL", "PROVIDER_MODE"])("rejects a missing %s", (name) => {
    expect(problems({ ...mock, [name]: undefined })).toEqual([expect.stringContaining(name)]);
  });

  it("treats an empty or blank value as missing", () => {
    expect(problems({ ...mock, REDIS_URL: "" })).toEqual(["REDIS_URL is missing"]);
    expect(problems({ ...mock, REDIS_URL: "  " })).toEqual(["REDIS_URL is missing"]);
  });

  it.each(["LLM_BASE_URL", "LLM_API_KEY", "LLM_MODEL"])("requires %s only in live mode", (name) => {
    expect(problems({ ...live, [name]: undefined })).toEqual([`${name} is missing`]);
    expect(problems({ ...mock, [name]: undefined })).toEqual([]);
  });

  it("checks METRICS_PORT", () => {
    expect(problems({ ...mock, METRICS_PORT: "9464" })).toEqual([]);
    for (const value of ["0", "http", "70000"]) {
      expect(problems({ ...mock, METRICS_PORT: value })).toEqual([expect.stringContaining("METRICS_PORT")]);
    }
  });

  it("reports every problem at once", () => {
    const found = problems({}).join("\n");
    for (const name of ["DATABASE_URL", "REDIS_URL", "PROVIDER_MODE"]) expect(found).toContain(name);
  });

  it("never prints a value, even an invalid one", () => {
    const env = {
      ...live,
      DATABASE_URL: "mysql://user:hunter2@db/app",
      LLM_BASE_URL: "planted-key",
      PROVIDER_MODE: "live",
    };
    const text = problems(env).join("\n");
    expect(text).toContain("DATABASE_URL");
    expect(text).not.toMatch(/hunter2|planted-key/);
    expect(problems({ ...mock, PROVIDER_MODE: "secret-mode" }).join()).not.toContain("secret-mode");
  });
});
