import { expect, it } from "vitest";
import { waitFor, workerHarness } from "./workerHarness";

const { llm, finished, startRun, startWorker, stop } = workerHarness(3);

// The accepted downside: after a hard kill the interrupted step runs again.
// Slow because the dead worker's lock lasts 30s, and then a check every 10s has
// to notice. A check can be skipped, so allow for a few.
it("does not lose a run when the worker is killed outright", { timeout: 85_000 }, async () => {
  const id = await startRun();
  const first = startWorker();
  await waitFor(() => llm.calls.includes("step-b"));
  await stop(first, "SIGKILL");
  startWorker();
  await waitFor(() => finished(id), 75_000);
  expect(llm.calls).toEqual(["step-a", "step-b", "step-b", "step-c", "step-d"]);
});
