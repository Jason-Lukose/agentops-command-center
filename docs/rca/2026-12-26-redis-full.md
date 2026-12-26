# RCA: runs stopped starting because Redis was full

Blameless. Synthetic data only. This was a planned exercise, not a real incident.

- **Date:** 2026-12-26
- **Author:** Claude (AI assistant), who also acted as the responder
- **Status:** draft, waiting for Jason's review
- **Environment and commit:** local one-node kind cluster, commit `5cfa5e9`, mock LLM provider

**How the fault was chosen.** `deploy/exercise.sh start` picked it at random and hid the answer until `reveal`. The responder did not know which fault was active, but had read the fault scripts earlier and so knew the list of possible faults. The times below are therefore faster than a first-time responder should expect.

## Summary

Something other than AgentOps filled Redis to its memory limit, so new runs were saved but could not be queued. It lasted 3 minutes 32 seconds. Deleting the foreign keys fixed it, and every waiting run continued by itself.

## Impact

- **Users saw:** new runs stayed `queued`. The site and existing runs could still be read.
- **Duration:** 08:56:14 to 08:59:46 (3 min 32 s)
- **Runs:** 14 accepted, at least 10 delayed, 0 failed, 0 lost. The longest wait was 198 s.
- **Data:** none lost. Every run was already in PostgreSQL.

## Timeline

UTC. Alert times were read every 10 seconds before the fix and every 5 after it, so they can be late by that much.

| Time | Event | Source |
|---|---|---|
| 08:56:14 | Fault injected | `exercise.sh reveal` |
| 08:56:14 | First `failed to enqueue run` | Web log |
| 08:56:19 | Responder started watching | Shell |
| 08:56:25 | `AgentOpsRedisFull` pending | Prometheus |
| 08:58:31 | `AgentOpsRedisFull` seen firing | Prometheus |
| 08:58:41 | Cause identified: 152 foreign keys, Redis at its limit | Runbook commands |
| 08:58:58 | Confirmed that nothing was still writing them | `CLIENT LIST`, idle time, key count |
| 08:59:05 | Keys deleted | Shell |
| 08:59:25 | Alert seen cleared | Prometheus |
| 08:59:46 | No run left `queued` or `running` | PostgreSQL |

**Time to detect:** 2 min 17 s  **Time to diagnose:** 27 s after the alert  **Time to recover:** 41 s after the fix

## Cause

Redis held 152 keys named `cache:report:N`, about 1.25 MB each, with no expiry. AgentOps uses only `bull:` and `recovery:` keys.

```text
used_memory_human:192.39M
maxmemory_human:192.00M
maxmemory_policy:noeviction
 152 cache:report:N
errorstat_OOM:count=166
```

With `noeviction`, a full Redis refuses writes instead of deleting data, so the web could not add jobs. That is intended: an evicting policy would have silently deleted queued runs.

## Contributing factors

- Redis has one memory limit for everything stored in it, so any other writer can use up the queue's space.
- The alert waits 2 minutes, to ignore short peaks. That is most of the detection time.
- The runbook said to find the writer but did not say how.

## Fix

The runbook's delete command, with the prefix `cache:report:`. It worked as written, and memory fell to 2.43 MB. Workers queued the waiting runs again at their next recovery pass, 31 to 36 seconds later. No restart was needed.

## Prevention

| Action | Type (prevent / detect / respond) | Owner | Status |
|---|---|---|---|
| Add commands to the runbook that group foreign keys and show who is connected | respond | Claude | done |
| Keep Redis for AgentOps only. The chart's network policy already limits who can connect; for an external Redis, use a separate instance | prevent | Whoever installs it | documented |
| Consider an earlier warning alert at 75% | detect | Jason | open |

## What went well

- One alert fired and named the right problem and runbook section.
- No accepted run was lost, and none had to be started again by hand.

## What was unclear or slow

- The missing writer check, now added to [RUNBOOK.md](../RUNBOOK.md).
- The responder's first two sets of commands failed on a shell mistake (`zsh` does not split a command kept in a variable). The runbook's own form, a shell function, works.
