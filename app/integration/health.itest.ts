import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { outageProxy, selectRedisDb, testEnv, type OutageProxy } from "./env";
import { waitFor, workerHarness } from "./workerHarness";

const REDIS_DB = 4;
const { startWorker } = workerHarness(REDIS_DB);
const workerUrl = `http://127.0.0.1:${18080 + REDIS_DB}/health`;

let postgres: OutageProxy;
let redis: OutageProxy;
let live: () => Response;
let ready: () => Promise<Response>;

beforeAll(async () => {
  postgres = await outageProxy(testEnv.DATABASE_URL);
  redis = await outageProxy(selectRedisDb(REDIS_DB));
  await redis.down(); // The first test starts both processes without Redis.
  process.env.DATABASE_URL = postgres.url;
  process.env.REDIS_URL = redis.url;

  // Load fresh copies that connect through the proxies.
  const { vi } = await import("vitest");
  vi.resetModules();
  delete (globalThis as { prisma?: unknown }).prisma;
  delete (globalThis as { runsQueue?: unknown }).runsQueue;
  ({ GET: live } = await import("@/app/api/health/live/route"));
  ({ GET: ready } = await import("@/app/api/health/ready/route"));
});

afterAll(async () => {
  await postgres.down();
  await redis.down();
});

async function web() {
  const response = await ready();
  return { code: response.status, status: (await response.json()).status, live: live().status };
}

async function worker() {
  const get = (path: string) =>
    fetch(`${workerUrl}/${path}`).then(
      (r) => r.status,
      () => 0,
    );
  return { ready: await get("ready"), live: await get("live") };
}

describe("health endpoints (K-02)", () => {
  it("starts without Redis, then recovers by itself", async () => {
    startWorker({ DATABASE_URL: postgres.url, REDIS_URL: redis.url });
    await waitFor(async () => (await worker()).live === 200);
    expect(await worker()).toEqual({ ready: 503, live: 200 });
    expect(await web()).toEqual({ code: 200, status: "degraded", live: 200 });

    await redis.up();
    await waitFor(async () => (await worker()).ready === 200 && (await web()).status === "ok");

    // PostgreSQL down: nobody is ready, nobody is restarted.
    await postgres.down();
    expect(await web()).toEqual({ code: 503, status: "unavailable", live: 200 });
    expect(await worker()).toEqual({ ready: 503, live: 200 });
    await postgres.up();
    await waitFor(async () => (await worker()).ready === 200 && (await web()).status === "ok");

    // Redis down later: the web stays ready, the worker does not.
    await redis.down();
    expect(await web()).toEqual({ code: 200, status: "degraded", live: 200 });
    expect(await worker()).toEqual({ ready: 503, live: 200 });
    await redis.up();
    await waitFor(async () => (await worker()).ready === 200 && (await web()).status === "ok");
  });
});
