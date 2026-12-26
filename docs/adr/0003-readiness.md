# ADR 0003: Redis does not gate web readiness

Date: 2026-12-25. Status: accepted, chosen by Jason. Task 1.9, requirement K-02.

## Context
A pod that fails liveness is restarted. A pod that fails readiness stops receiving traffic. Every web pod shares one Redis, so if Redis gates readiness, one Redis outage removes every web pod at once.

## Decision
| Endpoint | Web | Worker |
|---|---|---|
| Live | Process answers | Process answers |
| Ready | PostgreSQL required; Redis reported as `degraded` | PostgreSQL and Redis both required |

With Redis down, people can still read runs and traces. Starting or approving a run returns 503 before anything is saved.

Checks give up after 2 seconds, so probe timeouts must be longer than that.

## Downside accepted
"Ready" no longer means every feature works. A Redis outage must raise its own alert (Milestone 4). PostgreSQL still gates readiness, so its outage does take the whole UI down.
