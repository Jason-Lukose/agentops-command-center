import { beforeEach, describe, expect, it, vi } from "vitest";
import type { PrismaClient } from "@prisma/client";

const deps = vi.hoisted(() => ({ checkPostgres: vi.fn(), queueSnapshot: vi.fn() }));
vi.mock("../health", () => ({ checkPostgres: deps.checkPostgres }));
vi.mock("../queue", () => ({ queueSnapshot: deps.queueSnapshot }));

import { countLlmRequest, workerRegistry } from "../metrics";
import { webMetrics } from "../metricsServer";
import { ProviderTimeoutError, ProviderTransientError } from "../providers/provider";
import { executeRun } from "../runner";
import type { Provider } from "../types";
import { createFakePrisma, type FakeWorkflowStep } from "./testHelpers/fakePrisma";

/** The value of one series, such as `name{label="x"}`, or undefined if absent. */
function value(text: string, series: string): number | undefined {
  const line = text.split("\n").find((l) => l.startsWith(`${series} `));
  return line === undefined ? undefined : Number(line.slice(series.length + 1));
}

const worker = () => workerRegistry.metrics();
const llm = async (outcome: string) =>
  value(await worker(), `agentops_llm_requests_total{outcome="${outcome}"}`) ?? 0;

const ANSWER = { raw: "ok", tokensIn: 1, tokensOut: 1, costEstimate: 0 };

function runWorkflow(provider: Provider, stepTimeoutMs?: number) {
  const steps: FakeWorkflowStep[] = [
    {
      id: "step_secret_id",
      workflowId: "wf_secret_id",
      position: 0,
      type: "llm_prompt",
      name: "secret step name",
      config: { promptTemplate: "secret prompt" },
    },
  ];
  const { prisma } = createFakePrisma(
    { id: "wf_secret_id", steps },
    {
      id: "run_secret_id",
      workflowId: "wf_secret_id",
      status: "queued",
      input: { note: "secret input" },
      output: null,
      errorMessage: null,
      startedAt: null,
      finishedAt: null,
      latencyMs: null,
      createdAt: new Date(),
    },
  );
  return executeRun("run_secret_id", {
    prisma: prisma as unknown as PrismaClient,
    provider,
    stepTimeoutMs,
  });
}

beforeEach(() => {
  workerRegistry.resetMetrics();
  vi.spyOn(process.stdout, "write").mockReturnValue(true);
});

describe("worker metrics", () => {
  it("starts every known label combination at 0", async () => {
    vi.resetModules();
    const fresh = await (await import("../metrics")).workerRegistry.metrics();
    for (const series of [
      'agentops_runs_finished_total{status="succeeded"}',
      'agentops_runs_finished_total{status="failed"}',
      'agentops_llm_requests_total{outcome="ok"}',
      'agentops_llm_requests_total{outcome="transient_error"}',
      'agentops_llm_requests_total{outcome="error"}',
      'agentops_llm_requests_total{outcome="timeout"}',
      'agentops_step_retries_total{type="llm_prompt"}',
      'agentops_step_retries_total{type="eval"}',
      'agentops_step_duration_seconds_count{type="tool_api",status="failed"}',
      'agentops_step_duration_seconds_count{type="approval",status="awaiting_approval"}',
      "agentops_run_recoveries_total",
    ]) {
      expect(value(fresh, series), series).toBe(0);
    }
  });

  it("counts each attempt, the retry, the step, and the run once, with no run data", async () => {
    let calls = 0;
    await runWorkflow({
      complete: async () => {
        if (++calls === 1) throw new ProviderTransientError("secret error");
        return ANSWER;
      },
    });
    const text = await worker();

    expect(await llm("ok")).toBe(1);
    expect(await llm("transient_error")).toBe(1);
    expect(value(text, 'agentops_step_retries_total{type="llm_prompt"}')).toBe(1);
    expect(value(text, 'agentops_step_duration_seconds_count{type="llm_prompt",status="succeeded"}')).toBe(1);
    expect(value(text, 'agentops_runs_finished_total{status="succeeded"}')).toBe(1);
    expect(value(text, 'agentops_runs_finished_total{status="failed"}')).toBeUndefined();
    expect(text).not.toContain("secret");
  });

  it("counts a failed run and a provider error", async () => {
    await runWorkflow({
      complete: async () => {
        throw new Error("bad key");
      },
    });
    expect(await llm("error")).toBe(1);
    expect(value(await worker(), 'agentops_runs_finished_total{status="failed"}')).toBe(1);
  });

  it("counts a request cut off by the step limit once, as a timeout", async () => {
    await runWorkflow({ complete: () => new Promise(() => {}) }, 20);
    expect(await llm("timeout")).toBe(1);
    expect(await llm("ok")).toBe(0);
  });

  it("counts the provider's own timeout as a timeout, and a late answer only once", async () => {
    const limit = new AbortController();
    await expect(
      countLlmRequest(async () => {
        throw new ProviderTimeoutError();
      }, limit.signal),
    ).rejects.toThrow();

    let answer!: (v: string) => void;
    const late = countLlmRequest(() => new Promise<string>((resolve) => (answer = resolve)), limit.signal);
    limit.abort();
    answer("late");
    await late;

    expect(await llm("timeout")).toBe(2);
    expect(await llm("ok")).toBe(0);
  });
});

describe("web metrics", () => {
  const snapshot = {
    counts: { waiting: 1, active: 2, delayed: 3, failed: 4, paused: 5 },
    memoryUsedBytes: 1000,
    memoryMaxBytes: 2000,
  };

  it("reports queue and Redis values", async () => {
    deps.checkPostgres.mockResolvedValue("ok");
    deps.queueSnapshot.mockResolvedValue(snapshot);
    const text = await webMetrics();

    expect(value(text, 'agentops_dependency_up{dependency="postgres"}')).toBe(1);
    expect(value(text, 'agentops_dependency_up{dependency="redis"}')).toBe(1);
    expect(value(text, 'agentops_queue_jobs{state="failed"}')).toBe(4);
    expect(value(text, "agentops_queue_unfinished_jobs")).toBe(11);
    expect(value(text, "agentops_redis_memory_used_bytes")).toBe(1000);
    expect(value(text, "agentops_redis_memory_max_bytes")).toBe(2000);
    expect(text).not.toContain("agentops_runs_finished_total");
  });

  it("leaves queue and memory values out when Redis is down, not at 0 or stale", async () => {
    deps.checkPostgres.mockResolvedValue("unreachable");
    deps.queueSnapshot.mockRejectedValue(new Error("Redis did not answer in time"));
    const text = await webMetrics();

    expect(value(text, 'agentops_dependency_up{dependency="postgres"}')).toBe(0);
    expect(value(text, 'agentops_dependency_up{dependency="redis"}')).toBe(0);
    expect(text).not.toMatch(/agentops_(queue|redis)_/);
  });

  it("leaves the memory limit out when Redis has none", async () => {
    deps.checkPostgres.mockResolvedValue("ok");
    deps.queueSnapshot.mockResolvedValue({ ...snapshot, memoryMaxBytes: 0 });
    expect(await webMetrics()).not.toContain("agentops_redis_memory_max_bytes");
  });
});
