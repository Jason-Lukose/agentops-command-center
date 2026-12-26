import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Redis } from "ioredis";

const db = vi.hoisted(() => ({
  run: { findMany: vi.fn(), updateMany: vi.fn() },
  stepExecution: { updateMany: vi.fn(), aggregate: vi.fn() },
  $transaction: vi.fn(),
}));
const queue = vi.hoisted(() => ({ getRanges: vi.fn(), getJob: vi.fn(), add: vi.fn() }));
const connections = vi.hoisted(() => [] as { set: ReturnType<typeof vi.fn>; disconnected: boolean }[]);

vi.mock("../db", () => ({ prisma: db }));
vi.mock("../queue", () => ({
  getRunsQueue: () => queue,
  getRedisConnection: () => ({ url: "redis://test" }),
}));
// Only startRecovery makes a connection. This one behaves like Redis being down.
vi.mock("ioredis", () => ({
  Redis: class {
    disconnected = false;
    set = vi.fn(async () => {
      throw new Error("Redis is down");
    });
    constructor() {
      connections.push(this);
    }
    on() {}
    disconnect() {
      this.disconnected = true;
    }
  },
}));

import { workerRegistry } from "../metrics";
import { MAX_RECOVERIES, startRecovery, sweep } from "../recovery";

/** The few Redis commands the sweep uses. unlock() stands in for the lock expiring. */
function fakeRedis() {
  const values = new Map<string, string>();
  const sets = new Map<string, Set<string>>();
  const redis = {
    unlock: () => values.delete("recovery:lock"),
    values,
    async set(key: string, value: string) {
      if (values.has(key)) return null;
      values.set(key, value);
      return "OK";
    },
    get: async (key: string) => values.get(key) ?? null,
    smembers: async (key: string) => [...(sets.get(key) ?? [])],
    multi() {
      const chain = {
        del: (key: string) => (sets.delete(key), chain),
        sadd: (key: string, ...ids: string[]) => (
          sets.set(key, new Set([...(sets.get(key) ?? []), ...ids])),
          chain
        ),
        incr: (key: string) => (values.set(key, String(Number(values.get(key) ?? 0) + 1)), chain),
        pexpire: () => chain,
        exec: async () => [],
      };
      return chain;
    },
  };
  return redis;
}

let redis: ReturnType<typeof fakeRedis>;
let unfinished: string[];
/** Run IDs that have a live job. */
let jobs: string[];

/** One look, after the previous lock has expired. */
async function look() {
  redis.unlock();
  await sweep(redis as unknown as Redis, 1_000);
}

beforeEach(() => {
  vi.resetAllMocks();
  redis = fakeRedis();
  unfinished = ["run_1"];
  jobs = [];
  db.run.findMany.mockImplementation(async ({ where, take }) =>
    unfinished
      .filter((id) => !where.id || id > where.id.gt)
      .slice(0, take)
      .map((id) => ({ id })),
  );
  db.run.updateMany.mockResolvedValue({ count: 1 });
  db.stepExecution.aggregate.mockResolvedValue({ _sum: { latencyMs: 5 } });
  db.$transaction.mockImplementation(async (work) => work(db));
  queue.getRanges.mockImplementation(async () => [...jobs]);
  queue.getJob.mockImplementation(async (runId: string) => ({ data: { runId } }));
});

describe("sweep", () => {
  it("queues a run only after two looks without a job", async () => {
    await look();
    expect(queue.add).not.toHaveBeenCalled();
    await look();
    expect(queue.add).toHaveBeenCalledExactlyOnceWith(
      "run",
      { runId: "run_1" },
      expect.objectContaining({ jobId: "recover-run_1-1" }),
    );
  });

  it("does nothing while another worker holds the lock", async () => {
    await look();
    await sweep(redis as unknown as Redis, 1_000);
    expect(db.run.findMany).toHaveBeenCalledTimes(1);
    expect(queue.add).not.toHaveBeenCalled();
  });

  it("forgets a run that has a job again", async () => {
    await look();
    jobs = ["run_1"];
    await look();
    jobs = [];
    await look();
    expect(queue.add).not.toHaveBeenCalled();
  });

  it("asks only for runs that need a job, and jobs that can still run", async () => {
    await look();
    expect(db.run.findMany.mock.calls[0][0].where).toEqual({ status: { in: ["queued", "running"] } });
    expect(queue.getRanges).toHaveBeenCalledWith(
      ["active", "wait", "paused", "delayed", "prioritized"],
      0,
      -1,
    );
  });

  it("reads every page of runs and jobs", async () => {
    unfinished = Array.from({ length: 1_201 }, (_, i) => `run_${String(i).padStart(4, "0")}`);
    jobs = unfinished.slice(0, -1);
    await look();
    await look();
    expect(queue.add).toHaveBeenCalledTimes(1);
    expect(queue.add.mock.calls[0][1]).toEqual({ runId: "run_1200" });
  });

  it("counts each recovery, and a run given up on once", async () => {
    workerRegistry.resetMetrics();
    for (let i = 0; i < MAX_RECOVERIES * 2 + 2; i++) await look();
    db.run.updateMany.mockResolvedValue({ count: 0 }); // Already failed.
    await look();
    await look();

    const text = await workerRegistry.metrics();
    expect(text).toContain(`agentops_run_recoveries_total ${MAX_RECOVERIES}\n`);
    expect(text).toContain('agentops_runs_finished_total{status="failed"} 1\n');
  });

  it("does not count an attempt when queueing fails", async () => {
    queue.add.mockRejectedValueOnce(new Error("Redis is down"));
    await look();
    await expect(look()).rejects.toThrow("Redis is down");
    expect(redis.values.get("recovery:count:run_1")).toBeUndefined();
  });

  it(`fails the run after ${MAX_RECOVERIES} recoveries, without overwriting a finished one`, async () => {
    for (let i = 0; i < MAX_RECOVERIES * 2; i++) await look();
    expect(queue.add).toHaveBeenCalledTimes(MAX_RECOVERIES);
    expect(db.run.updateMany).not.toHaveBeenCalled();

    await look();
    await look();
    expect(queue.add).toHaveBeenCalledTimes(MAX_RECOVERIES);
    expect(db.run.updateMany).toHaveBeenCalledWith({
      where: { id: "run_1", status: { in: ["queued", "running"] } },
      data: expect.objectContaining({ status: "failed", finishedAt: expect.any(Date) }),
    });
    expect(db.stepExecution.updateMany).toHaveBeenCalledTimes(2);

    // The run finished just before the write: the guard matches nothing.
    db.stepExecution.updateMany.mockClear();
    db.run.updateMany.mockResolvedValue({ count: 0 });
    await look();
    await look();
    expect(db.stepExecution.updateMany).not.toHaveBeenCalled();
  });
});

describe("startRecovery", () => {
  afterEach(() => {
    vi.useRealTimers();
    vi.restoreAllMocks();
  });

  it("keeps trying while Redis is down, and stops when told", async () => {
    vi.useFakeTimers();
    const write = vi.spyOn(process.stdout, "write").mockReturnValue(true);
    const stop = startRecovery(100);
    const redis = connections.at(-1)!;

    await vi.advanceTimersByTimeAsync(350);
    expect(redis.set).toHaveBeenCalledTimes(3);
    expect(String(write.mock.calls[0][0])).toContain("run recovery failed");

    await stop();
    await vi.advanceTimersByTimeAsync(500);
    expect(redis.set).toHaveBeenCalledTimes(3);
    expect(redis.disconnected).toBe(true);
  });
});
