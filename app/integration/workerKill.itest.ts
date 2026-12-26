import { expect, it } from "vitest";
import { waitFor, workerHarness } from "./workerHarness";

const { llm, finished, startRun, startWorker, stop } = workerHarness(3);

// The accepted downside: after a hard kill the interrupted step runs again.
// Slow because BullMQ waits 30s for the dead worker's lock to expire.
it("does not lose a run when the worker is killed outright", { timeout: 100_000 }, async () => {
  const id = await startRun();
  const first = startWorker();
  await waitFor(() => llm.calls.includes("step-b"));
  await stop(first, "SIGKILL");
  startWorker();
  await waitFor(() => finished(id), 90_000);
  expect(llm.calls).toEqual(["step-a", "step-b", "step-b", "step-c", "step-d"]);
});
