import "dotenv/config";
import { Worker, type Job } from "bullmq";
import { prisma } from "../lib/db";
import { getRedisConnection, RUNS_QUEUE_NAME, type RunJobData } from "../lib/queue";
import { log, withLogContext } from "../lib/logger";
import { executeRun } from "../lib/runner";
import { validateConfigOrExit } from "../lib/config";

validateConfigOrExit();

const worker = new Worker<RunJobData>(
  RUNS_QUEUE_NAME,
  async (job: Job<RunJobData>) => {
    const { runId } = job.data;
    try {
      await withLogContext({ requestId: job.data.requestId }, () => executeRun(runId, { prisma }));
    } catch (err) {
      // Defensive top-level guard: executeRun handles its own step-level
      // errors, but if something unexpected escapes it we still want the
      // run to land in a terminal, visible state rather than hang forever.
      log.error("unhandled error executing run", { runId, err });
      await prisma.run
        .update({
          where: { id: runId },
          data: {
            status: "failed",
            errorMessage: err instanceof Error ? err.message : "Unhandled worker error",
            finishedAt: new Date(),
          },
        })
        .catch((updateErr) => {
          log.error("failed to mark run as failed", { runId, err: updateErr });
        });
      throw err;
    }
  },
  { connection: getRedisConnection(), concurrency: 1 },
);

worker.on("completed", (job) => {
  log.info("job finished", { runId: job.data.runId, requestId: job.data.requestId });
});

worker.on("failed", (job, err) => {
  log.error("job failed", { runId: job?.data.runId, requestId: job?.data.requestId, err });
});

worker.on("error", (err) => log.error("worker connection error", { err }));

log.info("worker started");

async function shutdown(signal: string) {
  log.info("worker shutting down", { signal });
  await worker.close();
  await prisma.$disconnect();
  process.exit(0);
}

process.on("SIGINT", () => void shutdown("SIGINT"));
process.on("SIGTERM", () => void shutdown("SIGTERM"));
