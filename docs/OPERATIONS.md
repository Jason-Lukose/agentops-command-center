# Operate AgentOps on Kubernetes

Upgrade, roll back, back up, and restore an install made with [INSTALL.md](INSTALL.md). The examples use the release and namespace `agentops`. Run them from the repository root.

`CHART` is the chart you install from: `deploy/chart`, or the downloaded file of a published release. **Do not mix them:** a published chart names its own images, and `deploy/chart` does not.

```bash
CHART=deploy/chart
```

You also need `jq`, for the failed-migration steps.

## Upgrade

1. **Back up first** (see below). A rollback does not undo database changes.
2. Build and push the new images, as in INSTALL.md step 1. For a published release, download the new chart instead ([VERIFY.md](VERIFY.md)) and set `CHART` to it.
3. Upgrade with your full values file:

```bash
helm upgrade agentops "$CHART" -n agentops -f my-values.yaml --wait --timeout 15m
```

What happens:

- One job changes the database. If it fails, Helm stops and the old version keeps running.
- Pods are then replaced one at a time. A web pod leaves only after its replacement is ready.
- A worker finishes its current step and hands the run to another worker. Runs in progress continue.

For a short time the old version runs against the new database. Every migration has to allow that, and `npm test` refuses the usual ways to break it.

## Roll back a bad release

If the new pods do not start, the old ones keep serving. Find the last good revision and return to it:

```bash
helm history agentops -n agentops
```

```bash
helm rollback agentops REVISION -n agentops --wait
```

Name the revision. After two failed upgrades, "the previous one" is itself a failed release.

**If the upgrade you are undoing turned autoscaling on,** add `--force-conflicts`. Without it, Helm stops with a conflict on `.spec.replicas` once workers have been added. If that already happened, run it again with the flag, then remove the leftover autoscaler: `kubectl -n agentops delete scaledobject agentops-worker`.

**The database stays on the newer schema.** That is safe for going back **one** version, because migrations must work with the previous version. To go back further, restore a backup taken with that version.

## A failed migration

**What you see:** `helm upgrade` fails and `agentops-migrate` is not `Completed`. The old version is still serving. Until you fix this, every later upgrade fails with `P3009`.

1. Read the error and note the migration's name:

```bash
kubectl -n agentops logs job/agentops-migrate -c migrate
```

2. Stop the job, because it keeps retrying after Helm gives up:

```bash
kubectl -n agentops delete job agentops-migrate --cascade=foreground
```

3. **Check for a half-finished change.** Statements before the failing one stay applied. Undo them by hand, or fix the migration so that it accepts them (`IF NOT EXISTS`).

4. Mark the migration as rolled back. This runs one command with the chart's own image and Secret. Use the values of the failed upgrade, and put the name in the first line:

```bash
MIGRATION=20260101000000_example
helm template agentops "$CHART" -n agentops -f my-values.yaml --show-only templates/migrate.yaml \
  | kubectl create --dry-run=client -f - -o json \
  | jq --arg name "$MIGRATION" '.metadata = {name: "agentops-operator"} | .spec.backoffLimit = 0
      | .spec.template.spec.containers[0].command =
        ["node", "node_modules/prisma/build/index.js", "migrate", "resolve", "--rolled-back", $name]' \
  | kubectl -n agentops create -f -
kubectl -n agentops wait --for=condition=complete job/agentops-operator --timeout=2m
kubectl -n agentops delete job agentops-operator
```

5. Upgrade again with the fixed migration.

## Back up

For the bundled PostgreSQL. With an external database, use your provider's backups.

```bash
deploy/backup.sh agentops-2026-12-25.dump
```

- The site stays up. The file is a consistent copy from the moment the backup began.
- The script reads the whole file back before it reports success. It never overwrites an existing file.
- **The file holds every run's input and output.** Only you can read it. Store it as carefully as the database, and away from the cluster.
- Nothing is scheduled. Run it from your own scheduler, and before every upgrade.
- Redis is not backed up. Workers queue unfinished runs again from PostgreSQL.
- Secrets are not in the backup. Keep them in your own secret manager.

## Restore into a new cluster

1. Follow INSTALL.md with `demoData: false`. Use the same version as the backup or a newer one. The passwords can be new.
2. Restore:

```bash
deploy/restore.sh agentops-2026-12-25.dump
```

3. Open the site and check your latest runs. Runs that were queued or running at backup time continue within about 30 seconds.

- Web and workers are stopped while it runs.
- The data is replaced in one transaction, so a failure leaves the database as it was.
- It refuses a database that already has runs. `--replace-existing-runs` overrides that, and **those runs are lost**.
- If the script itself is killed, web and workers can stay stopped. Run your `helm upgrade` command again to start them.

Both scripts use your current `kubectl` context. Choose another with `--context`, `--namespace`, or `--release`.

**What you lose:** everything since the last backup. For less, use an external PostgreSQL with point-in-time recovery.

## How this is tested

| Check | Proves |
|---|---|
| `deploy/check-upgrade.sh` | An upgrade with a migration, while runs are active, loses no run and fails no health check |
| `deploy/check-rollback.sh` | A release that cannot start, and one whose migration fails, are both recovered with the commands above |
| `deploy/check-restore.sh` | A backup restored into a new cluster is identical, and its paused and queued runs finish |

All three run in CI. Output is in [`docs/results`](results/).
