import { Redis } from "ioredis";
import { prisma } from "./db";
import { log } from "./logger";
import { runRecoveries, runsFinished } from "./metrics";
import { getRedisConnection, getRunsQueue, type RunJobData } from "./queue";
import { executionLatencyMs } from "./runner";

// PostgreSQL is the source of truth, but a run only moves when Redis has a job
// for it. The job can go missing: the web process dies between saving and
// queueing, BullMQ fails a job that stalled twice, or Redis starts empty after a
// restore. Every worker looks for such runs on a timer and queues them again.

const DEFAULT_INTERVAL_MS = 15_000;
export const MAX_RECOVERIES = 3;

/** Every state from which BullMQ will still run a job. Failed and completed are over. */
const LIVE_STATES = ["active", "wait", "paused", "delayed", "prioritized"] as const;
/** How many rows or jobs to read at a time. Not a cap: every page is read. */
const PAGE_SIZE = 500;

const LOCK_KEY = "recovery:lock";
const SUSPECTS_KEY = "recovery:suspects";
const countKey = (runId: string) => `recovery:count:${runId}`;
// Long enough to outlast a worker that keeps restarting with a backoff.
const SUSPECTS_TTL_MS = 10 * 60_000;
const COUNT_TTL_MS = 24 * 60 * 60_000;

/**
 * One look. A run that had no job on the previous look and still has none is
 * queued again, or failed once it has used up its recoveries. A single look is
 * not enough: a healthy run has no job for a moment, between the database write
 * and the enqueue.
 */
export async function sweep(redis: Redis, intervalMs: number, stopped = () => false): Promise<void> {
  // The lock is left to expire, never released. That lets one worker look per
  // interval, so two looks are always about an interval apart, and a dead
  // holder blocks the others for no longer than that.
  if ((await redis.set(LOCK_KEY, "1", "PX", intervalMs, "NX")) !== "OK") return;

  // Order matters. Reading runs first means a job added while we read is seen.
  const runIds = await unfinishedRunIds();
  const live = runIds.length > 0 ? await liveRunIds() : new Set<string>();
  const missing = runIds.filter((id) => !live.has(id));

  const suspects = new Set(await redis.smembers(SUSPECTS_KEY));
  // Replace the whole set, so a run that has a job again is forgotten. Runs
  // recovered now are left out: they need two new looks before the next time.
  const firstSeen = missing.filter((id) => !suspects.has(id));
  const update = redis.multi().del(SUSPECTS_KEY);
  for (let i = 0; i < firstSeen.length; i += PAGE_SIZE) {
    update.sadd(SUSPECTS_KEY, ...firstSeen.slice(i, i + PAGE_SIZE));
  }
  await update.pexpire(SUSPECTS_KEY, SUSPECTS_TTL_MS).exec();

  for (const runId of missing.filter((id) => suspects.has(id))) {
    if (stopped()) return;
    await recover(redis, runId);
  }
}

/** Runs that should have a job. A run awaiting approval is meant to have none. */
async function unfinishedRunIds(): Promise<string[]> {
  const ids: string[] = [];
  let page: { id: string }[];
  do {
    const last = ids.at(-1);
    page = await prisma.run.findMany({
      where: { status: { in: ["queued", "running"] }, ...(last ? { id: { gt: last } } : {}) },
      select: { id: true },
      orderBy: { id: "asc" },
      take: PAGE_SIZE,
    });
    ids.push(...page.map((run) => run.id));
  } while (page.length === PAGE_SIZE);
  return ids;
}

async function liveRunIds(): Promise<Set<string>> {
  const queue = getRunsQueue();
  // All job IDs in one atomic read, so a job moving between states cannot slip
  // past. Paging through each state separately could miss it.
  const jobIds = await queue.getRanges([...LIVE_STATES], 0, -1);
  const runIds = new Set<string>();
  for (let i = 0; i < jobIds.length; i += PAGE_SIZE) {
    const jobs = await Promise.all(jobIds.slice(i, i + PAGE_SIZE).map((id) => queue.getJob(id)));
    for (const job of jobs) {
      if (job) runIds.add((job.data as RunJobData).runId);
    }
  }
  return runIds;
}

async function recover(redis: Redis, runId: string): Promise<void> {
  const done = Number((await redis.get(countKey(runId))) ?? 0);
  if (done >= MAX_RECOVERIES) return giveUp(runId);

  const attempt = done + 1;
  // Same job name and data as enqueueRun, so older workers can run it. The fixed
  // ID means two sweeps that overlap add one job, not two.
  await getRunsQueue().add(
    "run",
    { runId },
    { jobId: `recover-${runId}-${attempt}`, removeOnComplete: 100, removeOnFail: 100 },
  );
  runRecoveries.inc();
  // Counted after the add, so a failed add does not use up an attempt.
  await redis.multi().incr(countKey(runId)).pexpire(countKey(runId), COUNT_TTL_MS).exec();
  log.warn("run had no job; queued it again", { runId, attempt });
}

/** Stops a run that keeps losing its job, for example by crashing every worker. */
async function giveUp(runId: string): Promise<void> {
  const errorMessage = `Gave up after ${MAX_RECOVERIES} recoveries: the run kept losing its queue job. A step may be crashing the worker.`;
  const failed = await prisma.$transaction(async (tx) => {
    const { count } = await tx.run.updateMany({
      // Never overwrite a run that finished, was canceled, or is now paused.
      where: { id: runId, status: { in: ["queued", "running"] } },
      data: {
        status: "failed",
        errorMessage,
        finishedAt: new Date(),
        latencyMs: await executionLatencyMs(tx, runId),
      },
    });
    if (count === 0) return false;
    await tx.stepExecution.updateMany({
      where: { runId, status: "running" },
      data: { status: "failed", errorMessage },
    });
    await tx.stepExecution.updateMany({ where: { runId, status: "pending" }, data: { status: "skipped" } });
    return true;
  });
  if (!failed) return;
  runsFinished.inc({ status: "failed" });
  log.error("gave up recovering run", { runId, status: "failed", attempt: MAX_RECOVERIES });
}

const STOP_WAIT_MS = 5_000;

/** Sweeps on a timer until the returned function is called. */
export function startRecovery(
  intervalMs = Number(process.env.RECOVERY_INTERVAL_MS || DEFAULT_INTERVAL_MS),
): () => Promise<void> {
  const { url } = getRedisConnection();
  // A connection of our own that gives up quickly. BullMQ's waits for Redis to
  // come back, which would leave a sweep hanging.
  const redis = new Redis(url, { maxRetriesPerRequest: 1, commandTimeout: 5_000 });
  redis.on("error", (err) => log.error("recovery connection error", { err }));

  let stopped = false;
  let current = Promise.resolve();
  let timer: NodeJS.Timeout;

  // The next timer is set only after a sweep ends, so sweeps never overlap.
  const schedule = (delayMs: number) => {
    timer = setTimeout(() => {
      current = sweep(redis, intervalMs, () => stopped)
        // Redis or PostgreSQL being down must not crash the worker.
        .catch((err) => log.error("run recovery failed; will try again", { err }))
        .then(() => {
          if (!stopped) schedule(intervalMs);
        });
    }, delayMs);
  };
  schedule(Math.min(intervalMs, 1_000));

  return async () => {
    stopped = true;
    clearTimeout(timer);
    // Let a sweep in progress finish, but never hold up shutdown for long.
    let giveUpTimer: NodeJS.Timeout | undefined;
    await Promise.race([
      current,
      new Promise<void>((resolve) => (giveUpTimer = setTimeout(resolve, STOP_WAIT_MS))),
    ]);
    clearTimeout(giveUpTimer);
    redis.disconnect();
  };
}
