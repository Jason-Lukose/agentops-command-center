import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { PrismaClient } from "@prisma/client";
import { currentRequestId, formatLog, withLogContext } from "@/lib/logger";
import { withErrorHandling } from "@/lib/errors";
import { executeRun } from "@/lib/runner";
import { ProviderTransientError } from "@/lib/providers/provider";
import { createFakePrisma } from "./testHelpers/fakePrisma";

const KEY = "planted-api-key";
const PROMPT = "planted prompt about a customer";

let lines: string[];

beforeEach(() => {
  lines = [];
  vi.stubEnv("LLM_API_KEY", KEY);
  vi.stubEnv("DATABASE_URL", "postgresql://user:p%40ss-planted@db/app");
  vi.spyOn(process.stdout, "write").mockImplementation((chunk) => {
    lines.push(String(chunk));
    return true;
  });
});
afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllEnvs();
});

describe("log format (K-05)", () => {
  it("writes one JSON object per line with the surrounding IDs", async () => {
    const line = await withLogContext({ requestId: "req-1" }, () =>
      withLogContext({ runId: "run-1" }, async () => {
        await Promise.resolve();
        return formatLog("info", "two\nlines", { stepId: "step-1" });
      }),
    );
    expect(line).not.toContain("\n");
    expect(JSON.parse(line)).toMatchObject({
      level: "info",
      requestId: "req-1",
      runId: "run-1",
      stepId: "step-1",
    });
  });

  it("removes the API key and database password, raw or URL-encoded", () => {
    const err = new Error(`bad key ${KEY}, tried postgresql://user:p%40ss-planted@db and p@ss-planted`);
    const line = formatLog("error", "failed", { err });
    expect(line).not.toMatch(/planted/);
    expect(line).toContain("[redacted]");
  });

  it("drops query arguments from Prisma errors but keeps the reason", () => {
    const err = new Error(`Invalid invocation:\n{ input: "${PROMPT}" }\n\nForeign key constraint failed`);
    err.name = "PrismaClientKnownRequestError";
    const line = formatLog("error", "failed", { err });
    expect(line).not.toContain(PROMPT);
    expect(line).toContain("Foreign key constraint failed");
  });

  it("drops the text quoted by JSON parse errors", () => {
    let err: unknown;
    try {
      JSON.parse(PROMPT);
    } catch (e) {
      err = e;
    }
    expect((err as Error).message).toContain("planted");
    expect(formatLog("error", "failed", { err })).not.toContain("planted");
  });
});

describe("request logging", () => {
  const call = (headers: Record<string, string> = {}) =>
    withErrorHandling(async (req: Request) => {
      void req;
      return new Response(currentRequestId());
    })(new Request("http://test/api/runs?secret=1", { headers }));

  it("keeps a valid incoming request ID and returns it", async () => {
    const res = await call({ "x-request-id": "abc-123" });
    expect(res.headers.get("x-request-id")).toBe("abc-123");
    expect(await res.text()).toBe("abc-123");
    expect(JSON.parse(lines[0])).toMatchObject({ requestId: "abc-123", path: "/api/runs", status: 200 });
    expect(lines.join()).not.toContain("secret=1");
  });

  it("replaces an unsafe request ID", async () => {
    const res = await call({ "x-request-id": 'x" injected' });
    expect(res.headers.get("x-request-id")).toMatch(/^[0-9a-f-]{36}$/);
  });
});

describe("runner logging", () => {
  it("logs steps and retries without the prompt, input, or model output", async () => {
    let calls = 0;
    const provider = {
      complete: async () => {
        calls += 1;
        if (calls === 1) throw new ProviderTransientError("status 503");
        return { raw: "planted output", tokensIn: 1, tokensOut: 1, costEstimate: 0 };
      },
    };
    const step = {
      id: "s0",
      workflowId: "wf_1",
      position: 0,
      type: "llm_prompt" as const,
      name: "Ask",
      config: { promptTemplate: `${PROMPT} {{text}}` },
    };
    const run = {
      id: "run_1",
      workflowId: "wf_1",
      status: "queued" as const,
      input: { text: "planted input" },
      output: null,
      errorMessage: null,
      startedAt: null,
      finishedAt: null,
      latencyMs: null,
      createdAt: new Date(),
    };
    const { prisma } = createFakePrisma({ id: "wf_1", steps: [step] }, run);
    await executeRun(run.id, { prisma: prisma as unknown as PrismaClient, provider });

    const entries = lines.map((l) => JSON.parse(l));
    expect(entries.map((e) => e.msg)).toEqual(["step retrying", "step finished", "run finished"]);
    expect(entries.every((e) => e.runId === "run_1")).toBe(true);
    expect(entries[1]).toMatchObject({ stepId: "s0", stepType: "llm_prompt", status: "succeeded" });
    expect(lines.join()).not.toContain("planted");
  });
});
