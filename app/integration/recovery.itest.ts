import { describe, expect, it } from "vitest";
import { Redis } from "ioredis";
import { setTimeout as sleep } from "node:timers/promises";
import { MAX_RECOVERIES, sweep } from "@/lib/recovery";
import { getRunsQueue } from "@/lib/queue";
import { STEPS, waitFor, workerHarness } from "./workerHarness";

const { llm, loadRun, finished, createRun, startRun, startWorker } = workerHarness(5);

describe("run recovery (K-17)", () => {
  it("finishes a run that was saved but never queued", async () => {
    const { id } = await createRun();
    startWorker({ RECOVERY_INTERVAL_MS: "300" });
    await waitFor(() => finished(id));
    expect(llm.calls).toEqual(STEPS);
  });

  it("does not queue a run again while it has a job", async () => {
    // One active and one waiting behind it, through many sweeps. The third was
    // never queued, which shows that the sweeps did happen.
    const active = await startRun();
    const waiting = await startRun();
    const lost = (await createRun()).id;
    startWorker({ RECOVERY_INTERVAL_MS: "100" });
    for (const id of [active, waiting, lost]) await waitFor(() => finished(id), 30_000);

    expect(llm.calls).toEqual([...STEPS, ...STEPS, ...STEPS]);
    expect(await getRunsQueue().getJobCounts("wait", "active", "completed", "failed")).toEqual({
      wait: 0,
      active: 0,
      completed: 3,
      failed: 0,
    });
  });

  it("fails a run that keeps losing its job, and leaves a paused run alone", async () => {
    const lost = (await createRun()).id;
    const paused = (await createRun("awaiting_approval")).id;
    const redis = new Redis(process.env.REDIS_URL!);
    const look = async () => {
      await sleep(80); // Longer than the lock.
      await sweep(redis, 50);
    };

    for (let attempt = 1; attempt <= MAX_RECOVERIES; attempt++) {
      await look();
      await look();
      const jobs = await getRunsQueue().getJobs(["wait"]);
      expect(jobs.map((job) => job.id)).toEqual([`recover-${lost}-${attempt}`]);
      await jobs[0].remove(); // The job is lost again.
    }
    await look();
    await look();
    await redis.quit();

    const run = await loadRun(lost);
    expect(run.status).toBe("failed");
    expect(run.errorMessage).toContain(`after ${MAX_RECOVERIES} recoveries`);
    expect(run.finishedAt).not.toBeNull();
    expect((await loadRun(paused)).status).toBe("awaiting_approval");
    expect(await getRunsQueue().getJobCounts("wait")).toEqual({ wait: 0 });
  });
});
