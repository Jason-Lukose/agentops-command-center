// Web only: kept out of queue.ts so the worker does not load Next.js.
import { ApiError } from "./errors";
import { pingQueue } from "./queue";

/**
 * Call before writing anything that must be followed by an enqueue. Turns a
 * Redis outage into a 503 with nothing saved, instead of a run that never starts.
 */
export async function assertQueueAvailable(): Promise<void> {
  try {
    await pingQueue();
  } catch {
    throw new ApiError("unavailable", "Runs cannot be started right now: the job queue is unreachable");
  }
}
