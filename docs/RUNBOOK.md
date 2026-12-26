# AgentOps runbook

For the on-call platform engineer. Commands assume the release and namespace are `agentops` and that you run them from the repository root. You need `kubectl`, Helm 4, and `jq`. Check that your `kubectl` context is the right cluster.

## Where to look first

```bash
kubectl -n agentops get pods
helm history agentops -n agentops
kubectl -n agentops get events --sort-by=.lastTimestamp | tail -20
```

With monitoring on, see which alerts are firing at <http://localhost:9090/alerts>, and open the AgentOps dashboard in Grafana. The service name below is the local cluster's; use your own Prometheus.

```bash
kubectl -n monitoring port-forward svc/monitoring-prometheus 9090:9090
```

**Several alerts at once?** Work down this list and take the first that matches. A broken database or Redis also stalls the queue.

| What you see | Go to |
|---|---|
| `agentops-migrate` is not `Completed`, or `AgentOpsMigrationFailed` | [A failed migration](#a-failed-migration) |
| `agentops-postgresql-0` missing or not ready, or `AgentOpsDatabaseDown` | [Database unavailable](#database-unavailable) |
| `AgentOpsRedisDown` or `AgentOpsRedisFull` | [Redis full](#redis-full) |
| A pod is not `Running` and ready, or `AgentOpsPodsNotStarting` | [Pods not starting](#pods-not-starting) |
| Pods are fine but runs stay `queued`, or `AgentOpsQueueStuck` | [A stuck queue](#a-stuck-queue) |
| Runs fail or are very slow, or `AgentOpsLlmFailing` | [LLM provider failing](#llm-provider-failing) |

**Good to know**

- PostgreSQL holds every run. Redis holds only the queue. Workers queue unfinished runs again within about a minute if their jobs are lost.
- A run in `awaiting_approval` is not stuck. It waits for a person.
- A `failed` run is never retried. Start it again.
- Alerts are not instant. Most take 1.5 to 4 minutes, `AgentOpsPodsNotStarting` about 6.
- After a failed upgrade, `--reset-then-reuse-values` (used below) takes its settings from the last revision that **succeeded**, not the failed one. Check `helm history` first.
- Do not delete volume claims. That erases data for good.

Define this once per shell. The Redis commands below use it (bundled Redis only; for your own Redis, use its `redis-cli`):

```bash
rcli() { kubectl -n agentops exec agentops-redis-0 -- redis-cli "$@"; }
```

The `helm upgrade` commands use `CHART`, the chart this release was installed from, **in the same version**. That is `deploy/chart`, or the downloaded file of a published release, such as `agentops-0.1.0.tgz`. The wrong one can name images that do not exist. `helm list -n agentops` shows the version.

```bash
CHART=deploy/chart
```

## Pods not starting

**Alert:** `AgentOpsPodsNotStarting`. It also fires when no web or no worker pod answers Prometheus.

**Users see:** often nothing, because the old pods keep serving during a bad upgrade. If no web pod is ready, the site returns 503.

### Diagnose

```bash
kubectl -n agentops get pods
kubectl -n agentops describe pod POD_NAME
kubectl -n agentops logs POD_NAME --previous
helm history agentops -n agentops
```

`logs --previous` only works for a container that has started and stopped, as in `CrashLoopBackOff`.

The `STATUS` column and the events at the end of `describe` tell you the cause.

| Status | Cause | Fix |
|---|---|---|
| `ImagePullBackOff`, `ErrImagePull`, `InvalidImageName` | Wrong repository or tag, or no registry credentials | [Roll back](#roll-back-the-release), or correct `images.*` or `images.pullSecrets` and upgrade |
| `CreateContainerConfigError` | The Secret or one of its keys is missing. `describe` names it | [Add the key](#add-a-missing-secret-key), or roll back |
| `CrashLoopBackOff`, log says `invalid configuration` | A bad setting. The log lists each one | Roll back, or correct the value and upgrade |
| `CrashLoopBackOff` or `OOMKilled` | The process dies. `describe` shows `OOMKilled` under `Last State` | If it began with an upgrade, roll back. For `OOMKilled`, raise `web.resources.limits.memory` or `worker.resources.limits.memory` |
| `Pending` | No node can take the pod: CPU, memory, taints, or an unbound volume | Add capacity or lower `resources.requests`. For a volume, check `kubectl -n agentops get pvc` |
| `Running` but not ready | It cannot reach PostgreSQL or Redis | [Database unavailable](#database-unavailable) or [Redis full](#redis-full) |

### Roll back the release

Take the last revision that worked. It is not always the previous one. An upgrade run without `--wait` can say `deployed` although its pods never started.

```bash
helm history agentops -n agentops
helm rollback agentops REVISION -n agentops --wait
```

**If the upgrade you are undoing turned autoscaling on,** add `--force-conflicts`. Without it, Helm stops with a conflict on `.spec.replicas` once workers have been added. If that already happened, run it again with the flag, then remove the leftover autoscaler: `kubectl -n agentops delete scaledobject agentops-worker`.

A rollback does not undo database changes. That is safe for one version back. See [OPERATIONS.md](OPERATIONS.md#roll-back-a-bad-release).

### Add a missing Secret key

`KEY` is the name from the error. The value is read without appearing on screen. Waiting pods start by themselves within a minute or two. If the upgrade had already failed, run it again with the same values, so that Helm records it as deployed.

```bash
read -rs VALUE
printf '{"stringData":{"KEY":"%s"}}' "$VALUE" \
  | kubectl -n agentops patch secret agentops-secrets --type=merge --patch-file=/dev/stdin
unset VALUE
```

### Confirm recovery

```bash
kubectl -n agentops rollout status deployment agentops-web
kubectl -n agentops rollout status deployment agentops-worker
```

Every pod is ready, the alert clears, and a new run succeeds.

## A stuck queue

**Alert:** `AgentOpsQueueStuck`: jobs are waiting and no step has finished.

**Users see:** runs stay `queued`. Pods can all look healthy and every health check can pass.

### Diagnose

First rule out the database and Redis. Then:

```bash
kubectl -n agentops get deployment agentops-worker
kubectl -n agentops get scaledobject
rcli HGET bull:runs:meta paused
rcli LLEN bull:runs:wait
rcli LLEN bull:runs:paused
rcli LLEN bull:runs:active
kubectl -n agentops logs -l app.kubernetes.io/component=worker --tail=30 --prefix
```

`get scaledobject` reports an unknown resource type if KEDA is not installed. That is fine.

| What you find | Cause | Fix |
|---|---|---|
| `HGET` prints `1` | The queue is paused | Resume it (below) |
| ScaledObject shows `PAUSED` as `True` | Autoscaling was paused, which can hold the workers at any number, even `0` | Unpause it (below) |
| Worker deployment at `0` replicas, no ScaledObject | Someone scaled it down | Scale it up (below) |
| Workers ready, not paused, `wait` above 0, nothing `active` | Workers are no longer taking jobs | `kubectl -n agentops rollout restart deployment agentops-worker` |
| Worker pods crashing or not ready | See [Pods not starting](#pods-not-starting) | |

### Fix

**Resume a paused queue.** This does what BullMQ's `Queue.resume()` does. No job is lost.

```bash
rcli EVAL "if redis.call('EXISTS','bull:runs:paused')==1 then redis.call('RENAME','bull:runs:paused','bull:runs:wait') end; redis.call('HDEL','bull:runs:meta','paused'); redis.call('ZADD','bull:runs:marker',0,'0'); return 'resumed'" 0
```

**Unpause autoscaling.** The workers return within a minute.

```bash
kubectl -n agentops annotate scaledobject agentops-worker autoscaling.keda.sh/paused- autoscaling.keda.sh/paused-replicas-
```

**Scale workers up, without autoscaling only.** Use `worker.replicas` from your values (default 2). A different number makes the next `helm upgrade` stop on a conflict.

```bash
kubectl -n agentops scale deployment agentops-worker --replicas=2
```

With autoscaling on, do not scale by hand: KEDA undoes it within a minute, even from `0`. To change the range, upgrade with `autoscaling.minReplicas` and `autoscaling.maxReplicas`.

A worker restart is safe: each worker finishes its step and returns the run to the queue.

### Confirm recovery

`rcli LLEN bull:runs:wait` falls to 0, `queued` runs move, the alert clears, and a new run succeeds.

## Database unavailable

**Alert:** `AgentOpsDatabaseDown`. `AgentOpsQueueStuck` may follow.

**Users see:** 503 from the site, because no web pod is ready.

### Diagnose

```bash
kubectl -n agentops get statefulset,pod,pvc
kubectl -n agentops describe pod agentops-postgresql-0
kubectl -n agentops logs agentops-postgresql-0 --tail=50
kubectl -n agentops exec agentops-postgresql-0 -- df -h /var/lib/postgresql/data
kubectl -n agentops logs -l app.kubernetes.io/component=web --tail=30 --prefix
```

| What you find | Cause | Fix |
|---|---|---|
| StatefulSet shows `0/0` | Scaled to zero | `kubectl -n agentops scale statefulset agentops-postgresql --replicas=1` |
| Pod `Pending` | No node has room, or the volume cannot attach | Fix the node or storage that `describe` names |
| Log says `No space left on device` | The volume is full | Expand the claim (needs a storage class that allows it). **Never delete files from the data directory** |
| `OOMKilled` | Memory limit too low | Raise `postgresql.resources.limits.memory` and upgrade |
| PostgreSQL log says `password authentication failed` (the web log does not) | The Secret changed, but the password inside PostgreSQL did not | Set it (below) |
| Pod ready, web still cannot connect | Network policy or DNS | `kubectl -n agentops get networkpolicy,service` |
| No `agentops-postgresql` StatefulSet | You use an external database | Check the provider's status, and `database-url` in the Secret |

**Set the password inside PostgreSQL** to the value of `postgres-password` in the Secret, then restart the app. `psql` asks for it twice. This prints the value, so make sure no one can see your screen: `kubectl -n agentops get secret agentops-secrets -o jsonpath='{.data.postgres-password}' | base64 -d`

```bash
kubectl -n agentops exec -it agentops-postgresql-0 -- psql -U agentops -d agentops -c '\password agentops'
kubectl -n agentops rollout restart deployment agentops-web agentops-worker
```

If the data itself is damaged or gone, restore a backup: [OPERATIONS.md](OPERATIONS.md#restore-into-a-new-cluster). **Everything since that backup is lost.**

### Confirm recovery

```bash
kubectl -n agentops rollout status statefulset agentops-postgresql
kubectl -n agentops get pods
```

Web pods become ready by themselves and the alert clears. Interrupted runs continue within about a minute. A run caught in the middle of a step can show `failed` with a database error, or `Gave up after 3 recoveries`. Start those again.

## Redis full

**Alerts:** `AgentOpsRedisFull` (over 90% of `maxmemory`), `AgentOpsRedisDown` (unreachable).

**Users see:** runs can be read, but not run.

| | Starting or approving a run |
|---|---|
| Full | `Run created but not yet queued; a worker will queue it automatically` |
| Down | 503, `the job queue is unreachable`. Nothing is saved |

### Diagnose

```bash
kubectl -n agentops get statefulset agentops-redis
kubectl -n agentops get pod agentops-redis-0
kubectl -n agentops logs agentops-redis-0 --tail=50
rcli INFO memory | grep -E 'used_memory_human|maxmemory_human|maxmemory_policy'
rcli --memkeys
```

`maxmemory_policy` must be `noeviction`. Never change it: any other policy silently deletes queued work.

### Fix: full

**Something else is in Redis.** AgentOps only uses keys starting with `bull:` and `recovery:`. List the others:

```bash
rcli --scan | grep -vE '^(bull|recovery):' | sed 's/[0-9][0-9]*/N/g' | sort | uniq -c
```

Find out who writes them. Compare the connected addresses with the pods. Any address that is not an AgentOps pod or `127.0.0.1` is a suspect. `IDLETIME` is the seconds since a key was last used, so a high number means the writer has stopped.

```bash
rcli CLIENT LIST | grep -oE ' addr=[0-9.]+' | sort | uniq -c
kubectl -n agentops get pods -o wide
rcli OBJECT IDLETIME KEY_NAME
```

Stop the writer. Then delete them by their own prefix. **This data is gone for good**, so check with its owner first.

```bash
kubectl -n agentops exec agentops-redis-0 -- sh -c "redis-cli --scan --pattern 'PREFIX:*' | xargs -r redis-cli UNLINK"
```

**The queue itself is too big.** Raise the limit. Redis keeps its data through the restart. Keep `maxMemoryMb` at or below half the memory limit.

```bash
helm upgrade agentops "$CHART" -n agentops --reset-then-reuse-values \
  --set redis.maxMemoryMb=384,redis.resources.limits.memory=768Mi --wait
```

**Do not run `FLUSHALL` or `FLUSHDB`.** It destroys the queue and anything else stored there.

### Fix: down

| What you find | Fix |
|---|---|
| StatefulSet shows `0/0` | `kubectl -n agentops scale statefulset agentops-redis --replicas=1` |
| Pod `Pending` or `OOMKilled` | Fix the node, storage, or memory limit that `describe` names |
| Log says `Bad file format reading the append only file` | [Repair the file](#repair-a-damaged-redis-file) |
| No `agentops-redis` StatefulSet | You use an external Redis. Check it, and `redis-url` in the Secret |

### Repair a damaged Redis file

**This cuts the file off at the first damaged byte.** Queue entries after that point are lost. Runs are still in PostgreSQL and are queued again. Stop Redis, then start a temporary pod on its volume:

```bash
kubectl -n agentops scale statefulset agentops-redis --replicas=0
kubectl -n agentops wait --for=delete pod/agentops-redis-0 --timeout=2m
IMAGE=$(kubectl -n agentops get statefulset agentops-redis -o jsonpath='{.spec.template.spec.containers[0].image}')
kubectl -n agentops apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata: { name: redis-repair }
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: { runAsNonRoot: true, runAsUser: 999, runAsGroup: 1000, fsGroup: 1000, seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: repair
      image: $IMAGE
      command: [sleep, "900"]
      securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: [ALL] } }
      volumeMounts: [{ name: data, mountPath: /data }]
  volumes: [{ name: data, persistentVolumeClaim: { claimName: data-agentops-redis-0 } }]
EOF
kubectl -n agentops wait --for=condition=Ready pod/redis-repair --timeout=2m
```

Keep a copy, repair (it asks you to confirm), and start Redis again:

```bash
kubectl -n agentops exec redis-repair -- cp -a /data/appendonlydir /data/appendonlydir.damaged
kubectl -n agentops exec -it redis-repair -- redis-check-aof --fix /data/appendonlydir/appendonly.aof.manifest
kubectl -n agentops delete pod redis-repair
kubectl -n agentops scale statefulset agentops-redis --replicas=1
```

Once everything works, remove the copy: `kubectl -n agentops exec agentops-redis-0 -- rm -r /data/appendonlydir.damaged`

### Confirm recovery

```bash
rcli INFO memory | grep -E 'used_memory_human|maxmemory_human'
```

The alert clears, a new run succeeds, and runs left `queued` continue by themselves within about a minute.

## LLM provider failing

**Alert:** `AgentOpsLlmFailing`: more than half of requests to the provider fail.

**Users see:** runs fail at a model step, or take much longer. The site itself is fine.

### Diagnose

The error is on the failed run, in the web page or at `/api/runs/RUN_ID`. Then check what the workers are configured to call, and what it answers. Neither command prints the key.

```bash
kubectl -n agentops logs -l app.kubernetes.io/component=worker --tail=50 --prefix | grep -E 'step retrying|step finished'
kubectl -n agentops get deployment agentops-worker -o json \
  | jq '.spec.template.spec.containers[0].env[] | select(.name | test("^(PROVIDER_MODE|LLM_BASE_URL|LLM_MODEL)$"))'
kubectl -n agentops exec deploy/agentops-worker -- node -e 'fetch(process.env.LLM_BASE_URL.replace(/\/+$/,"")+"/models",{headers:{authorization:"Bearer "+process.env.LLM_API_KEY}}).then(r=>console.log(r.status),e=>console.log(e.message))'
helm history agentops -n agentops
```

| Status or error | Cause | Fix |
|---|---|---|
| 401, 403 | Key wrong or expired. Not retried | Replace the key (below) |
| 400, 404 | Wrong URL or model name | Roll back, or correct `provider.baseUrl` or `provider.model` |
| 429 | Rate limit | Run fewer workers (`worker.replicas` or `autoscaling.maxReplicas`) and upgrade, or wait |
| 5xx, network error, timeout | Provider outage, or your network blocks it | Check the provider's status page. Wait, or move to another provider |

### Fix

**It started with a change you made.** [Roll back](#roll-back-the-release).

**Replace the key.** Workers read it only when they start.

```bash
read -rs KEY
printf '{"stringData":{"llm-api-key":"%s"}}' "$KEY" \
  | kubectl -n agentops patch secret agentops-secrets --type=merge --patch-file=/dev/stdin
unset KEY
kubectl -n agentops rollout restart deployment agentops-web agentops-worker
```

**Move to another provider.** Put its key in the Secret first. A new provider can cost money and receives your run data, so get the owner's agreement.

```bash
helm upgrade agentops "$CHART" -n agentops --reset-then-reuse-values \
  --set provider.mode=live,provider.baseUrl=https://llm.example.com/v1,provider.model=MODEL_NAME --wait
```

Keep `provider.mode=live` in that command. Without it, after a failed upgrade the release can fall back to `mock`.

Do not switch to `provider.mode=mock` to make errors stop. It returns made-up answers that look like real ones.

### Confirm recovery

A new run succeeds and the alert clears a few minutes later (it looks at the last 5 minutes). Runs that failed stay failed. Start them again.

## A failed migration

**Alert:** `AgentOpsMigrationFailed`.

**Users see:** nothing. `helm upgrade` failed before touching the pods, and the old version keeps serving. Every later upgrade fails with `P3009` until this is resolved.

### Diagnose

```bash
kubectl -n agentops get jobs,pods -l app.kubernetes.io/component=migrate
kubectl -n agentops logs job/agentops-migrate -c migrate
helm history agentops -n agentops
```

A log that shows only a connection error means no migration ran. See [Database unavailable](#database-unavailable), then run the upgrade again.

### Fix

Follow [OPERATIONS.md: A failed migration](OPERATIONS.md#a-failed-migration). **A migration can be half applied**, so do its step 3 before upgrading again.

If you do not have the values file of the failed upgrade, get it from Helm. `REVISION` is the failed one.

```bash
helm get values agentops -n agentops --revision REVISION -o yaml > my-values.yaml
```

If there is no fixed migration yet, stop after step 4. The old version keeps serving. Delete the failed job if it is still there, which clears the alert:

```bash
kubectl -n agentops delete job agentops-migrate --ignore-not-found --cascade=foreground
```

### Confirm recovery

The next `helm upgrade` succeeds, `agentops-migrate` is `Completed`, the alert clears, and a new run succeeds.

## How this is tested

`deploy/check-runbook.sh` injects each of these faults into the local cluster, waits for its alert, applies the fix, and confirms recovery. The faults are in `deploy/faults/`. It covers one cause per section (two for Redis), not every row in the tables.
