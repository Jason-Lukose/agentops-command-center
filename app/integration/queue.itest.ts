import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
import { Redis } from "ioredis";
import { NextRequest } from "next/server";
import { prisma } from "@/lib/db";
import { enqueueRun } from "@/lib/queue";
import { POST as startRun } from "@/app/api/runs/route";
import { POST as approveRun } from "@/app/api/runs/[id]/approve/route";
import { outageProxy, selectRedisDb, type OutageProxy } from "./env";

const redisUrl = selectRedisDb(1);
let redis: OutageProxy;
let workflowId: string;

function post(body: unknown) {
  return new NextRequest("http://test/api", { method: "POST", body: JSON.stringify(body) });
}

/** Resolves to the response and how long it took, or fails after 8 seconds. */
async function timed(call: Promise<Response>) {
  const start = Date.now();
  const giveUp = new Promise<never>((_, reject) =>
    setTimeout(() => reject(new Error("no response after 8 seconds")), 8_000),
  );
  const response = await Promise.race([call, giveUp]);
  return { response, ms: Date.now() - start };
}

beforeAll(async () => {
  redis = await outageProxy(redisUrl);
  process.env.REDIS_URL = redis.url;
  const workflow = await prisma.workflow.create({
    data: { name: "queue test", steps: { create: [{ position: 0, type: "approval", name: "Review" }] } },
    include: { steps: true },
  });
  workflowId = workflow.id;
});

afterAll(() => prisma.$disconnect());

describe("queue connection", () => {
  it("does not open a new Redis connection for every enqueue in production", async () => {
    vi.stubEnv("NODE_ENV", "production");
    const admin = new Redis(redisUrl);
    // Only this file's Redis database: other test files connect to theirs at any time.
    const connections = async () => (String(await admin.client("LIST")).match(/ db=1 /g) ?? []).length;
    await enqueueRun("warm-up");
    const before = await connections();
    for (let i = 0; i < 50; i++) await enqueueRun(`run-${i}`);
    expect(before).toBeGreaterThan(0);
    expect((await connections()) - before).toBe(0);

    await admin.quit();
    vi.unstubAllEnvs();
  });
});

describe("with Redis down", () => {
  beforeAll(() => redis.down());
  afterAll(() => redis.up());

  it("refuses to start a run within 3 seconds and creates no row", async () => {
    const before = await prisma.run.count({ where: { workflowId } });
    const { response, ms } = await timed(startRun(post({ workflowId })));
    expect(response.status).toBe(503);
    expect(ms).toBeLessThan(3_000);
    expect(await prisma.run.count({ where: { workflowId } })).toBe(before);
  });

  it("refuses an approval within 3 seconds and leaves the run awaiting approval", async () => {
    const step = await prisma.workflowStep.findFirstOrThrow({ where: { workflowId } });
    const run = await prisma.run.create({
      data: {
        workflowId,
        status: "awaiting_approval",
        steps: { create: [{ stepId: step.id, position: 0, status: "awaiting_approval" }] },
      },
    });
    const { response, ms } = await timed(approveRun(post({}), { params: Promise.resolve({ id: run.id }) }));
    expect(response.status).toBe(503);
    expect(ms).toBeLessThan(3_000);

    const after = await prisma.run.findUniqueOrThrow({ where: { id: run.id }, include: { steps: true } });
    expect(after.status).toBe("awaiting_approval");
    expect(after.steps[0].status).toBe("awaiting_approval");
  });
});

describe("after Redis returns", () => {
  it("starts runs again without a restart", async () => {
    await expect
      .poll(async () => (await startRun(post({ workflowId }))).status, { timeout: 15_000, interval: 500 })
      .toBe(202);
  });
});
