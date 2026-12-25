import { describe, expect, it, vi } from "vitest";
import type { PrismaClient } from "@prisma/client";
import { parseConfig } from "@/lib/config";
import { MAX_WORKFLOW_STEPS } from "@/lib/limits";
import { getProvider, resetProviderCache } from "@/lib/providers";
import { OpenAiCompatProvider } from "@/lib/providers/openaiCompatProvider";
import { ProviderTransientError } from "@/lib/providers/provider";
import { executeRun } from "@/lib/runner";
import type { Provider } from "@/lib/types";
import { workflowCreateSchema } from "@/lib/validation/schemas";
import { createFakePrisma } from "./testHelpers/fakePrisma";

describe("maximum steps (G-15)", () => {
  const workflow = (count: number) => ({
    name: "wf",
    steps: Array.from({ length: count }, () => ({ type: "transform", name: "s" })),
  });

  it("accepts the limit and rejects one more", () => {
    expect(workflowCreateSchema.safeParse(workflow(MAX_WORKFLOW_STEPS)).success).toBe(true);
    const over = workflowCreateSchema.safeParse(workflow(MAX_WORKFLOW_STEPS + 1));
    expect(over.error?.issues[0].message).toContain("at most 20 steps");
  });
});

describe("output token limit (G-15)", () => {
  const reply = (finish_reason: string) =>
    vi.fn<typeof fetch>(async () =>
      Response.json({ choices: [{ message: { content: "text" }, finish_reason }] }),
    );
  const provider = (fetchImpl: typeof fetch) =>
    new OpenAiCompatProvider({
      baseUrl: "https://x.test",
      apiKey: "k",
      model: "m",
      maxOutputTokens: 77,
      fetchImpl,
    });

  it("sends the limit with every request", async () => {
    const fetchImpl = reply("stop");
    await provider(fetchImpl).complete({ prompt: "p" });
    expect(JSON.parse(String(fetchImpl.mock.calls[0][1]?.body))).toMatchObject({ max_tokens: 77 });
  });

  it("is always set on the provider the app uses", async () => {
    const fetchImpl = reply("stop");
    vi.stubGlobal("fetch", fetchImpl);
    vi.stubEnv("PROVIDER_MODE", "live");
    vi.stubEnv("LLM_BASE_URL", "https://x.test");
    vi.stubEnv("LLM_API_KEY", "k");
    vi.stubEnv("LLM_MODEL", "m");
    resetProviderCache();
    await getProvider().complete({ prompt: "p" });
    resetProviderCache();
    vi.unstubAllEnvs();
    vi.unstubAllGlobals();
    expect(JSON.parse(String(fetchImpl.mock.calls[0][1]?.body))).toMatchObject({ max_tokens: 1024 });
  });

  it("fails clearly instead of passing on a cut-off answer", async () => {
    await expect(provider(reply("length")).complete({ prompt: "p" })).rejects.toThrow(
      "LLM_MAX_OUTPUT_TOKENS",
    );
  });
});

describe("step time limit (G-15)", () => {
  function setup() {
    const step = {
      id: "s0",
      workflowId: "wf_1",
      position: 0,
      type: "llm_prompt" as const,
      name: "Slow",
      config: { promptTemplate: "p" },
    };
    const run = {
      id: "run_1",
      workflowId: "wf_1",
      status: "queued" as const,
      input: {},
      output: null,
      errorMessage: null,
      startedAt: null,
      finishedAt: null,
      latencyMs: null,
      createdAt: new Date(),
    };
    return createFakePrisma({ id: "wf_1", steps: [step] }, run);
  }

  async function runWith(provider: Provider) {
    const { prisma, runs } = setup();
    const start = Date.now();
    await executeRun("run_1", { prisma: prisma as unknown as PrismaClient, provider, stepTimeoutMs: 50 });
    return { run: runs.get("run_1"), ms: Date.now() - start };
  }

  it("fails a step whose provider never answers, and cancels the call", async () => {
    let signal: AbortSignal | undefined;
    const { run, ms } = await runWith({
      complete: (req) => {
        signal = req.signal;
        return new Promise(() => {});
      },
    });
    expect(run?.status).toBe("failed");
    expect(run?.errorMessage).toContain("time limit");
    expect(ms).toBeLessThan(1_000);
    expect(signal?.aborted).toBe(true);
  });

  it("counts retries against the same limit", async () => {
    let calls = 0;
    const { run } = await runWith({
      complete: async () => {
        calls += 1;
        await new Promise((resolve) => setTimeout(resolve, 30));
        throw new ProviderTransientError("busy");
      },
    });
    expect(run?.errorMessage).toContain("time limit");
    expect(calls).toBe(2);
  });
});

describe("limit settings", () => {
  const env = { DATABASE_URL: "postgresql://db/app", REDIS_URL: "redis://r", PROVIDER_MODE: "mock" };

  it.each(["0", "-5", "abc", "1.5"])("rejects %s", (value) => {
    expect(() => parseConfig({ ...env, STEP_TIMEOUT_SECONDS: value })).toThrow("STEP_TIMEOUT_SECONDS");
    expect(() => parseConfig({ ...env, LLM_MAX_OUTPUT_TOKENS: value })).toThrow("LLM_MAX_OUTPUT_TOKENS");
  });

  it("are optional", () => {
    expect(() => parseConfig(env)).not.toThrow();
  });
});
