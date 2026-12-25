import { Queue, type RedisOptions } from "bullmq";
import { currentRequestId, log } from "./logger";

// Single Redis connection config shared by the API (producer) and the
// worker (consumer). BullMQ requires maxRetriesPerRequest: null.
// https://docs.bullmq.io/guide/going-to-production#maxretriesperrequest
//
// NOTE: we intentionally pass plain connection options (not a shared IORedis
// instance) — bullmq bundles its own ioredis version, and the top-level
// `ioredis` package's types are structurally incompatible with it, so
// letting each Queue/Worker manage its own connection avoids a type (and
// potential runtime) mismatch between the two ioredis copies.

export function getRedisConnection(): RedisOptions & { url: string } {
  const url = process.env.REDIS_URL;
  // Startup validation already guarantees this. Never fall back to localhost.
  if (!url) throw new Error("REDIS_URL is missing");
  return {
    url,
    maxRetriesPerRequest: null,
  };
}

export const RUNS_QUEUE_NAME = "runs";

export interface RunJobData {
  runId: string;
  /** The web request that queued this job. Missing on jobs from older versions. */
  requestId?: string;
}

const globalForQueue = globalThis as unknown as {
  runsQueue: Queue<RunJobData> | undefined;
};

/** One queue, and so one Redis connection, per process. */
export function getRunsQueue(): Queue<RunJobData> {
  if (globalForQueue.runsQueue) return globalForQueue.runsQueue;
  const queue = new Queue<RunJobData>(RUNS_QUEUE_NAME, {
    // A web request must fail fast when Redis is down, so commands are not
    // held back until it returns. The worker keeps the patient defaults.
    connection: { ...getRedisConnection(), enableOfflineQueue: false },
  });
  queue.on("error", (err) => log.error("queue connection error", { err }));
  globalForQueue.runsQueue = queue;
  return queue;
}

const REDIS_TIMEOUT_MS = 2_000;

/** Throws if Redis does not answer within 2 seconds. */
export async function pingQueue(): Promise<void> {
  let timer: NodeJS.Timeout | undefined;
  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error("Redis did not answer in time")), REDIS_TIMEOUT_MS);
  });
  // Even connecting waits forever while Redis is down, so time the whole check.
  const ping = getRunsQueue().client.then((client) => client.info());
  try {
    await Promise.race([ping, timeout]);
  } finally {
    clearTimeout(timer);
  }
}

/** Enqueues a run for the worker to (re)pick up. */
export async function enqueueRun(runId: string): Promise<void> {
  await getRunsQueue().add(
    "run",
    { runId, requestId: currentRequestId() },
    { removeOnComplete: 100, removeOnFail: 100 },
  );
}
