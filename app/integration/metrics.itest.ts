import type { AddressInfo } from "node:net";
import type { Server } from "node:http";
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
import { outageProxy, selectRedisDb, type OutageProxy } from "./env";
import { waitFor, workerHarness } from "./workerHarness";

const REDIS_DB = 6;
const { startWorker, startRun, finished } = workerHarness(REDIS_DB);
const workerUrl = `http://127.0.0.1:${18080 + REDIS_DB}/metrics`;

let postgres: OutageProxy;
let redis: OutageProxy;
let server: Server;
let webUrl: string;
const realUrls = { database: "", redis: "" };

beforeAll(async () => {
  realUrls.database = process.env.DATABASE_URL!;
  realUrls.redis = selectRedisDb(REDIS_DB);
  postgres = await outageProxy(realUrls.database);
  redis = await outageProxy(realUrls.redis);

  // Load a fresh copy of the web's metrics server that connects through the
  // proxies. The harness keeps its direct connections.
  process.env.DATABASE_URL = postgres.url;
  process.env.REDIS_URL = redis.url;
  vi.resetModules();
  // Both are cached on globalThis. From here on the whole file uses the proxied
  // queue, which the outage test can cut.
  delete (globalThis as { prisma?: unknown }).prisma;
  delete (globalThis as { runsQueue?: unknown }).runsQueue;
  const { startMetricsServer } = await import("@/lib/metricsServer");
  server = startMetricsServer(0);
  await new Promise((resolve) => server.once("listening", resolve));
  webUrl = `http://127.0.0.1:${(server.address() as AddressInfo).port}/metrics`;
  await fetch(webUrl); // Creates the proxied queue.
  process.env.DATABASE_URL = realUrls.database;
  process.env.REDIS_URL = realUrls.redis;
});

afterAll(async () => {
  server.close();
  await postgres.down();
  await redis.down();
});

async function scrape(url: string) {
  const start = Date.now();
  const response = await fetch(url);
  const text = await response.text();
  const value = (series: string) => {
    const line = text.split("\n").find((l) => l.startsWith(`${series} `));
    return line === undefined ? undefined : Number(line.slice(series.length + 1));
  };
  return { status: response.status, ms: Date.now() - start, text, value };
}

const up = async () => {
  const { value } = await scrape(webUrl);
  return [
    value('agentops_dependency_up{dependency="postgres"}'),
    value('agentops_dependency_up{dependency="redis"}'),
  ];
};

describe("metrics endpoints (K-14)", () => {
  it("counts a finished run in the worker", async () => {
    startWorker();
    const id = await startRun();
    await waitFor(() => finished(id));
    await waitFor(async () =>
      (await scrape(workerUrl)).text.includes('agentops_runs_finished_total{status="succeeded"} 1'),
    );

    const { value, text } = await scrape(workerUrl);
    expect(value('agentops_llm_requests_total{outcome="ok"}')).toBe(4);
    expect(value('agentops_step_duration_seconds_count{type="llm_prompt",status="succeeded"}')).toBe(4);
    expect(value("process_resident_memory_bytes")).toBeGreaterThan(0);
    expect(text).not.toContain(id);
  });

  it("counts every kind of waiting job, and serves only /metrics", async () => {
    const { Queue } = await import("bullmq");
    const queue = new Queue("runs", { connection: { url: realUrls.redis, maxRetriesPerRequest: null } });
    await queue.obliterate({ force: true });
    const data = { runId: "no-such-run" };
    await queue.add("run", data);
    await queue.add("run", data, { priority: 1 });
    await queue.add("run", data, { delay: 60_000 });

    let { value } = await scrape(webUrl);
    expect(value('agentops_queue_jobs{state="waiting"}')).toBe(2);
    expect(value('agentops_queue_jobs{state="delayed"}')).toBe(1);
    expect(value("agentops_queue_unfinished_jobs")).toBe(3);
    expect(value("agentops_redis_memory_used_bytes")).toBeGreaterThan(0);

    await queue.pause();
    ({ value } = await scrape(webUrl));
    expect(value('agentops_queue_jobs{state="paused"}')).toBe(1);
    expect(value('agentops_queue_jobs{state="waiting"}')).toBe(1); // The prioritized one.
    expect(value("agentops_queue_unfinished_jobs")).toBe(3);
    await queue.obliterate({ force: true });
    await queue.close();

    expect((await fetch(webUrl.replace("/metrics", "/api/runs"))).status).toBe(404);
  });

  it("answers 200 in under 3 seconds with either or both databases down", async () => {
    startWorker({ DATABASE_URL: postgres.url, REDIS_URL: redis.url });
    await waitFor(async () =>
      fetch(workerUrl).then(
        (r) => r.ok,
        () => false,
      ),
    );

    await redis.down();
    const noRedis = await scrape(webUrl);
    expect(noRedis.status).toBe(200);
    expect(noRedis.ms).toBeLessThan(3_000);
    expect(noRedis.value('agentops_dependency_up{dependency="redis"}')).toBe(0);
    expect(noRedis.text).not.toMatch(/agentops_(queue|redis)_/);
    expect(await up()).toEqual([1, 0]);

    await postgres.down();
    const nothing = await scrape(webUrl);
    expect(nothing.status).toBe(200);
    expect(nothing.ms).toBeLessThan(3_000);
    expect(await up()).toEqual([0, 0]);
    expect((await scrape(workerUrl)).status).toBe(200);

    await redis.up();
    await waitFor(async () => (await up())[1] === 1);
    await postgres.up();
    await waitFor(async () => (await up()).join() === "1,1");
  });
});
