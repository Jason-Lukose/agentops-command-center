# Case study: shipping an app to someone else's cluster

## Problem

An AI workflow tool that runs on the author's laptop is not something a bank or hospital can use. They host software themselves, upgrade it on their own schedule, and call no one at 2 a.m. The app worked, but it had no health checks, no safe shutdown, no install package, and no way back from a bad upgrade.

## Approach

1. **Audit before changing anything.** The original 135 tests stayed green throughout.
2. **Make the app safe to stop.** A worker told to shut down finishes its step, saves it, and returns the run to the queue.
3. **Package it** as one Helm chart that rejects bad settings by name before anything is deployed.
4. **Prove upgrade, rollback, and restore under load,** with a client that starts runs and polls health the whole time. Each check was also run against a deliberately harmful change, to show that it can fail.
5. **Break it on purpose.** A script injects faults, and each must raise an alert that links to a runbook entry whose fix is tested.

## Result

- **Upgrades:** three under load, each with a database change, in 21 to 22 seconds. None of 59 runs was lost, and none of 510 health checks failed.
- **Rollback:** healthy 1 second after the command, because the old version keeps serving until the new one is ready.
- **Restore:** 71 to 75 seconds from no cluster at all to working, with a small database.
- **Scaling:** 2 to 6 workers within 7 to 17 seconds of a burst, and back, with none of 269 runs lost.
- **Failures:** seven injected faults each raised an alert, and each documented fix worked.

All on one laptop with a mock AI provider. [Raw output](results/).

## What went wrong, and what it taught

- **A backup copy was cut short and reported as fine.** `kubectl exec` exited 0 after writing part of the file, in 13 of 15 trials. The restore now compares checksums. An exit code is not proof.
- **A failed run could be shown as succeeded** if its worker died at one exact moment. Building recovery for crashed workers is what exposed it.
- **The offline test caught its own leak.** The cluster had no internet, but pods could still look up internet names through Docker. The test now blocks and checks both.

## Trade-offs

| Choice | What it costs |
|---|---|
| A killed worker's step runs again | A step with outside effects must tolerate running twice |
| The site stays up when Redis is down | "Ready" no longer means that every feature works, so Redis has its own alert |
| Rollback never undoes database changes | Every change needs two releases to remove a column |
| Simple bundled databases | Production users must bring their own |

## What I would do next

- Have a platform engineer who has never seen it install it using only the guide.
- Test on several nodes, and lose one during an upgrade.
- Give steps an idempotency key, so that a repeated step is harmless.
- Add user accounts before any shared use.
