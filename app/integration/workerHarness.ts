import { spawn, type ChildProcess } from "node:child_process";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { afterAll, afterEach, beforeAll, beforeEach, expect } from "vitest";
import { Redis } from "ioredis";
import { prisma } from "@/lib/db";
import { enqueueRun, getRunsQueue } from "@/lib/queue";
import { testEnv, selectRedisDb } from "./env";

export const STEPS = ["step-a", "step-b", "step-c", "step-d"];
export const CALL_MS = 600;

/**
 * Real worker processes against a fake LLM server. The server counts calls, so
 * "ran exactly once" is measured from outside the app.
 */
export function workerHarness(redisDb: number) {
  const redisUrl = selectRedisDb(redisDb);
  const llm = { status: 200, calls: [] as string[] };
  const workers: ChildProcess[] = [];
  let workflowId: string;

  const server = createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    const { status } = llm;
    llm.calls.push(JSON.parse(body).messages[0].content);
    setTimeout(() => {
      res.writeHead(status, { "content-type": "application/json" });
      res.end(JSON.stringify({ choices: [{ message: { content: "ok" }, finish_reason: "stop" }] }));
    }, CALL_MS);
  });

  beforeAll(async () => {
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    const steps = STEPS.map((name, position) => ({
      position,
      name,
      type: "llm_prompt" as const,
      config: { promptTemplate: name },
    }));
    const workflow = await prisma.workflow.create({
      data: { name: "worker test", steps: { create: steps } },
    });
    workflowId = workflow.id;
  });

  beforeEach(async () => {
    llm.status = 200;
    llm.calls = [];
    const redis = new Redis(redisUrl);
    await redis.flushdb();
    await redis.quit();
  });

  afterEach(() => {
    for (const worker of workers.splice(0)) worker.kill("SIGKILL");
  });

  afterAll(async () => {
    server.close();
    await getRunsQueue().close();
    await prisma.$disconnect();
  });

  const loadRun = (id: string) =>
    prisma.run.findUniqueOrThrow({ where: { id }, include: { steps: { orderBy: { position: "asc" } } } });

  return {
    llm,
    loadRun,
    finished: async (id: string) => (await loadRun(id)).status === "succeeded",

    /** Saved but not queued, as if the web process died in between. */
    createRun: (status: "queued" | "awaiting_approval" = "queued") =>
      prisma.run.create({ data: { workflowId, status } }),

    async startRun() {
      const run = await prisma.run.create({ data: { workflowId } });
      await enqueueRun(run.id);
      return run.id;
    },

    startWorker(extraEnv: Record<string, string> = {}) {
      const child = spawn(process.execPath, ["--import", "tsx", "src/worker/index.ts"], {
        env: {
          ...process.env,
          ...testEnv,
          DATABASE_URL: process.env.DATABASE_URL, // This test file's own database.
          REDIS_URL: redisUrl,
          PROVIDER_MODE: "live",
          LLM_BASE_URL: `http://127.0.0.1:${(server.address() as AddressInfo).port}`,
          LLM_API_KEY: "test",
          LLM_MODEL: "test",
          STEP_TIMEOUT_SECONDS: "10",
          WORKER_HEALTH_PORT: String(18080 + redisDb),
          ...extraEnv,
        },
        stdio: "ignore",
      });
      workers.push(child);
      return child;
    },

    async stop(child: ChildProcess, signal: NodeJS.Signals) {
      const start = Date.now();
      const exited = new Promise<number | null>((resolve) => child.once("exit", resolve));
      child.kill(signal);
      return { code: await exited, ms: Date.now() - start };
    },
  };
}

export const waitFor = (check: () => unknown, timeout = 15_000) =>
  expect.poll(async () => Boolean(await check()), { timeout, interval: 50 }).toBe(true);
