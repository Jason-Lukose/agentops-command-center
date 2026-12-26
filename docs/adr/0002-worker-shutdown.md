# ADR 0002: The worker stops at a step boundary

Date: 2026-12-25. Status: accepted, chosen by Jason. Task 1.8, requirement K-03.

## Context
Kubernetes sends SIGTERM on every deploy, waits a grace period (30 seconds by default), then kills the process. The worker used to finish its whole run first. That time has no upper bound, because it depends on the customer's workflow.

## Options
1. Finish the whole run.
2. Finish the current step, save it, and return the run to the queue.
3. Abort immediately and repeat the step later.

## Decision
Option 2. The runner checks for shutdown before each step and before each retry. The worker then moves its job back to the queue with BullMQ's `moveToWait`, which is atomic, and another worker continues from the first unfinished step.

Shutdown takes at most one step limit (60 seconds by default). If a step ignores its limit, the worker exits 5 seconds later. The pod grace period will be the step limit plus 15 seconds.

## Evidence
`integration/shutdown.itest.ts`: across a SIGTERM, each step called the fake LLM server exactly once.

## Downside accepted
Steps are **at-least-once**, not exactly-once. After a hard kill or a crash, the interrupted step runs again (`integration/workerKill.itest.ts`), about 30 to 60 seconds later, once BullMQ sees the job has stalled. A future tool step with real side effects would need an idempotency key.

A step interrupted between retries starts again with a full set of retries.

## Update, 2026-12-25: finding dead workers faster
The hard-kill test failed once. BullMQ looks for dead workers every 30 seconds and guards each check with a Redis key that also lasts 30 seconds. When the timer fires up to 1 ms early, the check is skipped. A simulation of that timer and key hit this in 28% of 3,000 rounds. Recovery then took about 93 seconds instead of 63.

The worker now checks every 10 seconds, so a skipped check costs 10 seconds. The cost is a few more small Redis calls.
