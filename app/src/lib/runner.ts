import { Prisma, type PrismaClient } from "@prisma/client";
import { stepTimeoutMs } from "./limits";
import { log, withLogContext } from "./logger";
import { countLlmRequest, runsFinished, stepDuration, stepRetries } from "./metrics";
import { runExecutor, isRetryable } from "./executors";
import { persistEvaluationResult } from "./evaluators";
import { getProvider } from "./providers";
import { ProviderTransientError } from "./providers/provider";
import type { JsonValue, Provider, RunStatus } from "./types";

// 3 retries: the mock provider intentionally fails ~8% of calls, so a 3-call
// rubric attempt fails ~22% of the time; 4 total attempts puts run-level
// exhaustion at ~0.2% (measured live at 2 retries: 3 exhaustions in 40 runs).
const MAX_RETRIES = 3;
const TERMINAL_RUN_STATUSES = new Set<RunStatus>(["succeeded", "failed", "canceled"]);
const TERMINAL_RUN_STATUS_LIST: RunStatus[] = Array.from(TERMINAL_RUN_STATUSES);
const DONE_STEP_STATUSES = new Set(["succeeded", "skipped"]);

/** "interrupted" means the worker is stopping and the run still has steps to do. */
export type RunOutcome = "interrupted" | void;

export interface RunnerDeps {
  prisma: PrismaClient;
  provider?: Provider;
  /** Aborted when the worker is asked to stop. */
  shutdown?: AbortSignal;
  /** Overrides STEP_TIMEOUT_SECONDS, for tests. */
  stepTimeoutMs?: number;
}

/**
 * Executes (or resumes) a run: loads the workflow's ordered steps, resumes
 * from the first non-terminal StepExecution, runs each step's executor,
 * persists the trace, and stops cleanly on approval-pause or failure.
 *
 * ASSUMPTION: the "config mapping" that pipes prior output into the next
 * step's input (docs/ARCHITECTURE.md step 3) is: step 0's input is the run's
 * input payload; step N (N>0)'s input is step N-1's output. Steps that need
 * to reach further back reference `{{steps[i].output...}}` directly in their
 * config templates (see src/lib/template.ts), which executors resolve
 * against the full prior-output list, not just the immediate predecessor.
 */
export function executeRun(runId: string, deps: RunnerDeps): Promise<RunOutcome> {
  return withLogContext({ runId }, () => executeRunSteps(runId, deps));
}

async function executeRunSteps(runId: string, deps: RunnerDeps): Promise<RunOutcome> {
  const { prisma } = deps;
  const provider = deps.provider ?? getProvider();
  const timeLimitMs = deps.stepTimeoutMs ?? stepTimeoutMs();

  const run = await prisma.run.findUnique({ where: { id: runId } });
  if (!run) {
    log.error("run not found");
    return;
  }
  if (TERMINAL_RUN_STATUSES.has(run.status)) {
    return; // Already finished — idempotent no-op (e.g. a duplicate/late job).
  }

  const workflow = await prisma.workflow.findUnique({
    where: { id: run.workflowId },
    include: { steps: { orderBy: { position: "asc" } } },
  });
  if (!workflow) {
    await prisma.run.update({
      where: { id: runId },
      data: {
        status: "failed",
        errorMessage: `Workflow ${run.workflowId} not found`,
        finishedAt: new Date(),
      },
    });
    runsFinished.inc({ status: "failed" });
    return;
  }

  let executions = await prisma.stepExecution.findMany({ where: { runId }, orderBy: { position: "asc" } });

  if (executions.length === 0) {
    await prisma.stepExecution.createMany({
      data: workflow.steps.map((step) => ({
        runId,
        stepId: step.id,
        position: step.position,
        status: "pending" as const,
      })),
    });
    executions = await prisma.stepExecution.findMany({ where: { runId }, orderBy: { position: "asc" } });
  }

  const startedAt = run.startedAt ?? new Date();
  const runningUpdate = await prisma.run.updateMany({
    where: { id: runId, status: { notIn: TERMINAL_RUN_STATUS_LIST } },
    data: run.startedAt ? { status: "running" } : { status: "running", startedAt },
  });
  if (runningUpdate.count === 0) {
    // The run reached a terminal status (e.g. canceled) between our initial
    // load and this write — most likely the worker-start/cancel TOCTOU race.
    // Bail out without resurrecting it.
    log.warn("run already finished; not starting it");
    return;
  }

  // Approval steps are gates, not transformers: their pipeline contribution is
  // their input (the payload under review), not the {decision, note} blob the
  // approve/reject route writes to their output.
  const stepTypeByPosition = new Map(workflow.steps.map((s) => [s.position, s.type]));
  const priorOutputs: JsonValue[] = executions
    .filter((e) => e.status === "succeeded")
    .map((e) =>
      stepTypeByPosition.get(e.position) === "approval" ? (e.input as JsonValue) : (e.output as JsonValue),
    );

  for (let i = 0; i < workflow.steps.length; i++) {
    const step = workflow.steps[i];
    const execution = executions[i];

    if (DONE_STEP_STATUSES.has(execution.status)) {
      continue; // Already completed in a prior worker pass.
    }
    if (execution.status === "failed") {
      // The worker died after saving the failed step but before failing the
      // run. Finish that now, or the run would be reported as succeeded.
      return failRun(prisma, runId, workflow.steps.slice(i + 1), execution.errorMessage);
    }
    if (deps.shutdown?.aborted) return handBack(prisma, runId);

    const resolvedInput: JsonValue =
      i === 0 ? (run.input as JsonValue) : (priorOutputs[priorOutputs.length - 1] ?? null);
    const stepStart = Date.now();

    await prisma.stepExecution.update({
      where: { id: execution.id },
      data: { status: "running", input: (resolvedInput ?? Prisma.JsonNull) as Prisma.InputJsonValue },
    });

    // One time limit covers every attempt. The provider gets the signal so it can
    // cancel its request; the race below holds even if it ignores the signal.
    const timeLimit = AbortSignal.timeout(timeLimitMs);
    const timedOut = new Promise<never>((_, reject) => {
      timeLimit.addEventListener("abort", () =>
        reject(new Error(`Step passed its time limit of ${timeLimitMs / 1000} seconds`)),
      );
    });
    timedOut.catch(() => {}); // Also fires after a step that finished in time.
    const limitedProvider: Provider = {
      complete: (req) => countLlmRequest(() => provider.complete({ ...req, signal: timeLimit }), timeLimit),
    };

    let retryCount = 0;
    let outcome: Awaited<ReturnType<typeof runExecutor>> | undefined;

    for (let attempt = 0; attempt <= MAX_RETRIES; attempt++) {
      try {
        const attempted = runExecutor(step.type, {
          input: resolvedInput,
          config: step.config as JsonValue,
          priorOutputs,
          runInput: run.input as JsonValue,
          provider: limitedProvider,
        });
        outcome = await Promise.race([attempted, timedOut]);
        break;
      } catch (err) {
        const transient = err instanceof ProviderTransientError && !timeLimit.aborted;
        if (transient && isRetryable(step.type) && attempt < MAX_RETRIES) {
          if (deps.shutdown?.aborted) {
            // Leave the remaining attempts to the next worker.
            await prisma.stepExecution.update({ where: { id: execution.id }, data: { status: "pending" } });
            return handBack(prisma, runId);
          }
          retryCount += 1;
          stepRetries.inc({ type: step.type });
          log.warn("step retrying", { stepId: step.id, stepType: step.type, attempt: retryCount, err });
          continue;
        }
        outcome = {
          status: "failed",
          output: null,
          errorMessage: err instanceof Error ? err.message : "step execution failed",
        };
        break;
      }
    }

    // outcome is always assigned by the loop above (break on success, or on
    // final failure); this satisfies TypeScript's control-flow analysis.
    const result = outcome!;
    const latencyMs = Date.now() - stepStart;

    await prisma.stepExecution.update({
      where: { id: execution.id },
      data: {
        status: result.status,
        output: (result.output ?? Prisma.JsonNull) as Prisma.InputJsonValue,
        errorMessage: result.errorMessage ?? null,
        retryCount,
        latencyMs,
        tokensIn: result.tokensIn ?? null,
        tokensOut: result.tokensOut ?? null,
        costEstimate: result.costEstimate ?? null,
      },
    });

    stepDuration.observe({ type: step.type, status: result.status }, latencyMs / 1000);

    // The error text can quote run data, so it stays in the trace, not the log.
    log.info("step finished", {
      stepId: step.id,
      stepType: step.type,
      position: step.position,
      status: result.status,
      durationMs: latencyMs,
    });

    if (
      step.type === "eval" &&
      result.status === "succeeded" &&
      result.output &&
      typeof result.output === "object"
    ) {
      const evalOutput = result.output as { score?: unknown; passed?: unknown; details?: unknown };
      const evaluatorType = (step.config as { evaluatorType?: string }).evaluatorType;
      if (
        typeof evalOutput.score === "number" &&
        typeof evalOutput.passed === "boolean" &&
        (evaluatorType === "deterministic" || evaluatorType === "rubric" || evaluatorType === "llm_judge")
      ) {
        await persistEvaluationResult(prisma, {
          runId,
          stepExecutionId: execution.id,
          evaluatorType,
          result: {
            score: evalOutput.score,
            passed: evalOutput.passed,
            details: (evalOutput.details ?? {}) as JsonValue,
          },
        });
      }
    }

    if (result.status === "awaiting_approval") {
      const guarded = await prisma.run.updateMany({
        where: { id: runId, status: { notIn: TERMINAL_RUN_STATUS_LIST } },
        data: { status: "awaiting_approval" },
      });
      if (guarded.count === 0) {
        log.warn("run already finished; skipping awaiting_approval");
      }
      return; // Job completes cleanly; resume is driven by approve/reject.
    }

    if (result.status === "failed") {
      return failRun(prisma, runId, workflow.steps.slice(i + 1), result.errorMessage);
    }

    priorOutputs.push(result.output);
  }

  const finishedAt = new Date();
  const finalOutput = priorOutputs.length > 0 ? priorOutputs[priorOutputs.length - 1] : null;
  const guarded = await prisma.run.updateMany({
    where: { id: runId, status: { notIn: TERMINAL_RUN_STATUS_LIST } },
    data: {
      status: "succeeded",
      output: (finalOutput ?? Prisma.JsonNull) as Prisma.InputJsonValue,
      finishedAt,
      latencyMs: await executionLatencyMs(prisma, runId),
    },
  });
  if (guarded.count === 0) {
    log.warn("run already finished; skipping succeeded");
  } else {
    runsFinished.inc({ status: "succeeded" });
    log.info("run finished", { status: "succeeded" });
  }
}

/** Skips the steps after the failed one and marks the run failed. */
async function failRun(
  prisma: PrismaClient,
  runId: string,
  remainingSteps: { position: number }[],
  errorMessage: string | null | undefined,
): Promise<void> {
  if (remainingSteps.length > 0) {
    await prisma.stepExecution.updateMany({
      where: { runId, position: { in: remainingSteps.map((s) => s.position) } },
      data: { status: "skipped" },
    });
  }
  const guarded = await prisma.run.updateMany({
    where: { id: runId, status: { notIn: TERMINAL_RUN_STATUS_LIST } },
    data: {
      status: "failed",
      errorMessage: errorMessage ?? "Step failed",
      finishedAt: new Date(),
      latencyMs: await executionLatencyMs(prisma, runId),
    },
  });
  if (guarded.count === 0) {
    log.warn("run already finished; skipping failed");
  } else {
    runsFinished.inc({ status: "failed" });
    log.info("run finished", { status: "failed" });
  }
}

/** Shows the run as queued again. The worker returns its job to the queue. */
async function handBack(prisma: PrismaClient, runId: string): Promise<RunOutcome> {
  await prisma.run.updateMany({ where: { id: runId, status: "running" }, data: { status: "queued" } });
  log.info("run handed back to the queue");
  return "interrupted";
}

// Run latency = sum of step execution time. Wall-clock (finishedAt - startedAt)
// would count human approval wait, which is dwell time, not performance.
// Shared by the runner and the reject/cancel routes so the dashboard's
// avg(latencyMs) compares like with like. Returns null when nothing executed.
export async function executionLatencyMs(
  prisma: { stepExecution: Pick<PrismaClient["stepExecution"], "aggregate"> },
  runId: string,
): Promise<number | null> {
  const agg = await prisma.stepExecution.aggregate({
    where: { runId },
    _sum: { latencyMs: true },
  });
  return agg._sum.latencyMs ?? null;
}
