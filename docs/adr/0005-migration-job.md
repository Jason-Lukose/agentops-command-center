# ADR 0005: Migrations run in one Helm hook job

Date: 2026-12-25. Status: accepted. Task 2.2, requirement K-15.

## Options
1. Each pod migrates when it starts, in the app or an init container.
2. One job, run by Helm hooks.
3. The operator runs migrations by hand.

## Decision
Option 2: `post-install` and `pre-upgrade`.

- **After the first install,** because the bundled database does not exist before it. For a few seconds the web pods can be ready while the tables are missing. `helm install` returns only when the job is done.
- **If the first install times out,** the job has not run. Running `helm upgrade --install` again runs it as the pre-upgrade job, and this is the documented command.
- **Before each upgrade,** so new code never meets an old schema. If the job fails, Helm stops and the old version keeps running.
- The job has its own image with only the migration tool, so the web and worker images cannot change the schema by themselves.

Option 1 runs the migration once per pod, at the same time, on every restart. Option 3 is easy to forget.

## Downside accepted
Old code runs against the new schema during an upgrade, so every migration must work with the previous version (K-16, Milestone 3). `helm rollback` does not undo a migration. Tools that render the chart without Helm must support Helm hooks.
