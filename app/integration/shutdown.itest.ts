import { describe, expect, it } from "vitest";
import { getRunsQueue } from "@/lib/queue";
import { CALL_MS, STEPS, waitFor, workerHarness } from "./workerHarness";

const { llm, loadRun, finished, startRun, startWorker, stop } = workerHarness(2);

describe("worker shutdown (K-03)", () => {
  it("finishes the current step, hands the run back, and another worker completes it", async () => {
    const id = await startRun();
    const first = startWorker();
    await waitFor(() => llm.calls.includes("step-b"));
    const { code, ms } = await stop(first, "SIGTERM");

    expect(code).toBe(0);
    expect(ms).toBeLessThan(CALL_MS + 1_000);
    const between = await loadRun(id);
    expect(between.status).toBe("queued");
    expect(between.steps.map((s) => s.status)).toEqual(["succeeded", "succeeded", "pending", "pending"]);
    expect(await getRunsQueue().getJobCounts("wait", "active", "failed")).toEqual({
      wait: 1,
      active: 0,
      failed: 0,
    });

    startWorker();
    await waitFor(() => finished(id));
    expect(llm.calls).toEqual(STEPS); // Every step ran exactly once, in order.
  });

  it("stops retrying a failing step and leaves it for the next worker", async () => {
    llm.status = 503;
    const id = await startRun();
    const first = startWorker();
    await waitFor(() => llm.calls.length === 1);
    const { code } = await stop(first, "SIGTERM");

    expect(code).toBe(0);
    expect(llm.calls).toEqual(["step-a"]);
    expect((await loadRun(id)).steps[0].status).toBe("pending");

    llm.status = 200;
    startWorker();
    await waitFor(() => finished(id));
  });

  it("exits at once when idle", async () => {
    const id = await startRun();
    const worker = startWorker();
    await waitFor(() => finished(id));
    const { code, ms } = await stop(worker, "SIGTERM");
    expect(code).toBe(0);
    expect(ms).toBeLessThan(1_000);
  });
});
