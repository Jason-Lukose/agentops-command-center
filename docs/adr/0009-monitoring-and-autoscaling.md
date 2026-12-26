# ADR 0009: Monitoring and worker autoscaling

Date: 2026-12-26. Status: accepted. Tasks 4.1 to 4.5, requirements K-14, K-25, and K-27.

## Decision

| Topic | Choice | Instead of |
|---|---|---|
| Where metrics are served | An internal port on each pod | A path on the public site, where anyone with the password could read them |
| Queue depth | Reported by the web pods | Reported by workers, which would hide the queue exactly when every worker is down |
| A value that cannot be read | Left out | Reported as 0, which looks like an empty queue |
| Autoscaling signal | Unfinished jobs, waiting and running | CPU, which stays low while a worker waits for an AI provider |
| How KEDA reads it | From the web pods' metrics | From Redis, which needs the password and a gap in the database network policy |
| Fewest workers | 2, and never 0 | Scaling to zero, where a queued run waits for a pod to start |
| Losing the signal | Keep the current number of workers | Dropping to the minimum in the middle of an outage |
| Prometheus and KEDA | Installed by the platform team. Off by default in the chart | Bundling cluster-wide software in an app chart |
| Alerts | Each links to a runbook entry | Alerts that say what is wrong but not what to do |

## Downside accepted
- If web is down, there is no queue or dependency data. The alert for missing pods covers that case.
- A queue that is only partly stuck raises no alert while any worker makes progress.
- Fewer than 5 AI requests in 5 minutes never raise the provider alert.
- Turning autoscaling on or off for a running release needs one extra step ([INSTALL.md](../INSTALL.md#monitoring-and-autoscaling)).
- Five jobs per worker is a starting value, not a tuned one.
- Counters restart at 0 with each worker, so a few counts can be missed around a restart. PostgreSQL has the exact history.
