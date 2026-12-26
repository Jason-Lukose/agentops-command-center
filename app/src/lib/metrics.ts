import { Counter, Histogram, Registry } from "prom-client";
import { ProviderTimeoutError, ProviderTransientError } from "./providers/provider";
import type { StepType } from "./types";

// The worker's metrics. Names and labels are a contract with the dashboards and
// alerts. Labels come from fixed lists, never IDs, names, prompts, or run data.
// The web process has its own gauges, in metricsServer.ts.

export const workerRegistry = new Registry();
const registers = [workerRegistry];

const STEP_TYPES: StepType[] = ["llm_prompt", "tool_api", "transform", "approval", "eval"];

export const runsFinished = new Counter({
  name: "agentops_runs_finished_total",
  help: "Runs the worker moved to a final status",
  labelNames: ["status"] as const,
  registers,
});

export const stepDuration = new Histogram({
  name: "agentops_step_duration_seconds",
  help: "Time one step took, including its retries",
  labelNames: ["type", "status"] as const,
  buckets: [0.1, 0.25, 0.5, 1, 2.5, 5, 10, 20, 30, 45, 60, 90],
  registers,
});

export const stepRetries = new Counter({
  name: "agentops_step_retries_total",
  help: "Step attempts repeated after a transient failure",
  labelNames: ["type"] as const,
  registers,
});

const llmRequests = new Counter({
  name: "agentops_llm_requests_total",
  help: "Requests made to the LLM provider, by outcome",
  labelNames: ["outcome"] as const,
  registers,
});

export const runRecoveries = new Counter({
  name: "agentops_run_recoveries_total",
  help: "Runs queued again because their job was missing",
  registers,
});

// rate() misses the first increment of a series that did not exist before it.
for (const status of ["succeeded", "failed"]) runsFinished.inc({ status }, 0);
for (const outcome of ["ok", "transient_error", "error", "timeout"]) llmRequests.inc({ outcome }, 0);
for (const type of STEP_TYPES) {
  stepDuration.zero({ type, status: "succeeded" });
  stepDuration.zero({ type, status: "failed" });
}
stepDuration.zero({ type: "approval", status: "awaiting_approval" });
// Only the step types that call the provider are retried.
for (const type of ["llm_prompt", "eval"]) stepRetries.inc({ type }, 0);

/**
 * Counts one provider request and returns its result unchanged. A request still
 * open when the step's time limit passes counts as a timeout, because a provider
 * that ignores the signal may never settle.
 */
export function countLlmRequest<T>(request: () => Promise<T>, timeLimit: AbortSignal): Promise<T> {
  let counted = false;
  const count = (outcome: string) => {
    timeLimit.removeEventListener("abort", onAbort);
    if (counted) return;
    counted = true;
    llmRequests.inc({ outcome });
  };
  const onAbort = () => count("timeout");
  timeLimit.addEventListener("abort", onAbort);

  const result = new Promise<T>((resolve) => resolve(request()));
  result.then(
    () => count("ok"),
    (err) => {
      if (timeLimit.aborted || err instanceof ProviderTimeoutError) count("timeout");
      else count(err instanceof ProviderTransientError ? "transient_error" : "error");
    },
  );
  return result;
}
