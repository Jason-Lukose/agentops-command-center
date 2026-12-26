import "dotenv/config";
import { WaitingError, Worker, type Job } from "bullmq";
import { prisma } from "../lib/db";
import { getRedisConnection, RUNS_QUEUE_NAME, type RunJobData } from "../lib/queue";
import { log, withLogContext } from "../lib/logger";
import { runsFinished } from "../lib/metrics";
import { executeRun, type RunOutcome } from "../lib/runner";
import { validateConfigOrExit } from "../lib/config";
import { stepTimeoutMs } from "../lib/limits";
import { startRecovery } from "../lib/recovery";
import { startHealthServer } from "./healthServer";

validateConfigOrExit();

const shutdownRequest = new AbortController();

const worker = new Worker<RunJobData>(
  RUNS_QUEUE_NAME,
  async (job: Job<RunJobData>, token) => {
    const { runId } = job.data;
    let outcome: RunOutcome;
    try {
      outcome = await withLogContext({ requestId: job.data.requestId }, () =>
        executeRun(runId, { prisma, shutdown: shutdownRequest.signal }),
      );
    } catch (err) {
      // Defensive top-level guard: executeRun handles its own step-level
      // errors, but if something unexpected escapes it we still want the
      // run to land in a terminal, visible state rather than hang forever.
      log.error("unhandled error executing run", { runId, err });
      await prisma.run
        .updateMany({
          // Never overwrite a finished run. It also keeps the count exact.
          where: { id: runId, status: { notIn: ["succeeded", "failed", "canceled"] } },
          data: {
            status: "failed",
            errorMessage: err instanceof Error ? err.message : "Unhandled worker error",
            finishedAt: new Date(),
          },
        })
        .then(({ count }) => {
          if (count > 0) runsFinished.inc({ status: "failed" });
        })
        .catch((updateErr) => {
          log.error("failed to mark run as failed", { runId, err: updateErr });
        });
      throw err;
    }
    if (outcome === "interrupted") {
      // Same job, back in the queue in one atomic step. WaitingError tells
      // BullMQ that this is neither a success nor a failure.
      await job.moveToWait(token);
      throw new WaitingError();
    }
  },
  {
    connection: getRedisConnection(),
    concurrency: 1,
    // How often to look for runs whose worker died. BullMQ randomly skips a
    // check when its timer beats a Redis key that expires at the same moment,
    // so at the default 30s one skip adds 30s to the recovery. See ADR 0002.
    stalledInterval: 10_000,
  },
);

worker.on("completed", (job) => {
  log.info("job finished", { runId: job.data.runId, requestId: job.data.requestId });
});

worker.on("failed", (job, err) => {
  log.error("job failed", { runId: job?.data.runId, requestId: job?.data.requestId, err });
});

worker.on("error", (err) => log.error("worker connection error", { err }));

startHealthServer(Number(process.env.WORKER_HEALTH_PORT || 8081));

// Queues runs again when PostgreSQL says they are unfinished but no job exists.
const stopRecovery = startRecovery();

log.info("worker started");

// If a step ignores its time limit, exit anyway. BullMQ then treats the job as
// stalled and gives it to another worker. Kubernetes must wait longer than this.
const FORCE_EXIT_MS = stepTimeoutMs() + 5_000;

async function shutdown(signal: string) {
  if (shutdownRequest.signal.aborted) return;
  log.info("worker shutting down", { signal });
  shutdownRequest.abort();
  setTimeout(() => {
    log.error("shutdown took too long; exiting");
    process.exit(1);
  }, FORCE_EXIT_MS).unref();

  const recoveryStopped = stopRecovery(); // At once, so no new sweep starts.
  await worker.close(); // Takes no new jobs and waits for the current one.
  await recoveryStopped;
  await prisma.$disconnect();
  process.exit(0);
}

process.on("SIGINT", () => void shutdown("SIGINT"));
process.on("SIGTERM", () => void shutdown("SIGTERM"));
