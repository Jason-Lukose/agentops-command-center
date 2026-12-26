# PLAN: AgentOps on Kubernetes

Source: `PROJECT_REQUIREMENTS.md`, "Rules for every project" and Project 2.
Status: **Milestones 1 to 3 built, CI green, pull requests open. Milestones 4 and 5 built and passing locally on 2026-12-26, not pushed.** Still open: the first published release (5.2), the videos (5.4), and an install by someone else. The design quizzes are deferred to the end, also at Jason's request.
Researched 2026-12-25.

## Decisions made by Jason (2026-12-25)

| Topic | Decision | Downside accepted |
|---|---|---|
| Worker on SIGTERM | Finish the current step, save it, re-queue the run, exit | A hard kill can repeat the interrupted step (steps are at-least-once) |
| Web readiness | PostgreSQL gates readiness. Redis down means "degraded", and starting or approving a run returns 503 | "Ready" no longer means every feature works, so Redis needs its own alert |
| Bundled databases | Our own StatefulSets using official images. Production uses external databases | No failover or point-in-time recovery in the bundled option |
| Access | Optional basic auth at the gateway, from an existing Secret | Tied to the chosen gateway implementation |

## Audit findings

Moved to `docs/AUDIT.md`. The F-numbers below refer to that file.

## Tool check

Versions come from each project's GitHub releases, npm, or official docs on 2026-12-25.

| Tool | Current | Plan | Why |
|---|---|---|---|
| Kubernetes | 1.38.0 | **1.36** | Newest version supported by both KEDA 2.21 (1.34-1.36) and Envoy Gateway 1.10 (1.34-1.37). Matches the installed `kubectl` 1.36.1 |
| Local cluster | kind 0.33.0, k3d 5.9.0 | kind, node image v1.36.4 pinned by digest | Plain upstream Kubernetes, the same tool locally and in CI, and network policy support since 0.24 |
| Helm | 4.3.3 | Helm 4 | |
| Gateway API | 1.7.1 | The CRD version Envoy Gateway ships (1.6.1) | The controller sets the supported version |
| Envoy Gateway | 1.10.1 | 1.10.1 | |
| KEDA | 2.21.2 | 2.21.2 | Milestone 4 |
| Node.js | 24 and 26 are LTS | 24 | Supported until 2028-04. The laptop runs 26, so tests also run in the image |
| Next.js | 16.5.3 | 16.5.3 | Security fixes, same major version |
| Prisma | 8.0.1 | Latest 7.x (7.10.1) | A major upgrade adds risk without helping this project |
| BullMQ | 6.9.2 | Latest 5.x (5.81.6) | v6 has breaking changes. Two moderate advisories through its dependencies remain and get a recorded decision |
| PostgreSQL | 19.0 | 16 | Matches today's setup, supported until 2028-11 |
| Redis | 8.12.2 | 8.2 | Long support window (2030-09). Compose uses 7 today |
| Trivy | 0.77.0, action 0.36.0 | Same, pinned by commit SHA | See below |

### Outdated or missing in the requirements

1. **Trivy needs a caution.** In March 2026 attackers replaced most `trivy-action` tags and published malicious Trivy releases (CVE-2026-33634). Every third-party action will be pinned to a full commit SHA, not a tag.
2. **"Latest everything" does not work together.** KEDA does not list Kubernetes 1.37 or 1.38 as supported yet.
3. **The ingress-nginx note is correct.** The repository is now archived.
4. **The Bitnami note is correct.** Free images are limited to `latest` tags, which cannot be pinned by version.
5. **The Groq and OpenRouter presets in `.env.example` are dead.** Groq shut down `llama-3.3-70b-versatile` on 2026-08-16, and OpenRouter no longer lists the free Llama 3.3 model. Fixed in 1.1; the replacements are listed by each provider but have not been called.

### Free-tier limits

| Service | Limit | Effect |
|---|---|---|
| GitHub Actions | Free on standard runners for public repositories. This repository is public | No cost. Larger runners are billed |
| GitHub Container Registry | Public packages are free. Container storage is currently free, with a month's notice before any change | No cost |
| Docker Hub | Pulls are rate-limited per 6 hours | Preload images into kind and cache them in CI |
| Gemini free tier | Limits vary by project and are shown only in AI Studio | Tests and CI use the mock provider, never a live key |

No cloud account is needed for Project 2. Expected cost: $0.

## Milestone 1: Audit and harden

Covers K-01 to K-05, plus G-01 to G-05, G-07, and G-15. One task is one small commit.
**After every task, `npm test`, `npx tsc --noEmit`, and `npm run lint` must pass, with none of the original 135 tests removed or weakened.**
Commands run from `app/` unless noted. Scripts and test files named below are created by their task.

| # | Task | Proof |
|---|---|---|
| 1.1 | Record the audit in `docs/AUDIT.md`. Commit `.env.example` and replace the dead Groq model. Start `docs/ACCEPTANCE.md` | `git ls-files --error-unmatch .env.example` succeeds, and the README quick start works in a fresh clone |
| 1.2 | Upgrade Next.js to 16.5.3 and take fixes within current major versions. Record a decision for anything left | `npm audit --omit=dev --audit-level=high` exits 0 or every remaining item is recorded. `npm run build` and `npm run test:e2e` pass |
| 1.3 | Add CI for pull requests: format check, lint, types, tests, build, and a gitleaks scan. Pin actions by SHA | A pull request shows all jobs green. A test branch with a lint error and a fake secret goes red |
| 1.4 | Validate all configuration at startup in both processes, with no silent defaults | `npm test -- config`. Starting each process without `DATABASE_URL` exits non-zero and names the variable, never its value |
| 1.5 | Reuse one queue connection. When Redis is down, starting or approving a run returns 503 before anything is written | `npm run test:integration -- queue`: with Redis stopped, 503 within 3 seconds and no new or changed run row. 50 enqueues do not grow the connection count |
| 1.6 | Structured JSON logs with run, step, and request ID. The request ID travels from web to worker. Redact secrets and never log prompts | `npm test -- logger`, using a planted fake key and prompt. One run's web and worker logs share a request ID and parse with `jq` |
| 1.7 | LLM limits: maximum output tokens, a total time limit per step, and a maximum step count | `npm test -- limits`: an oversized workflow is rejected with 400, a slow step fails at its limit, and the request includes the token limit |
| 1.8 | Worker shutdown at a step boundary: stop retrying, save the step, return the job to the queue, exit | `npm run test:integration -- shutdown`: SIGTERM mid-run, exit 0 within the limit, a second worker finishes, and completed steps ran exactly once |
| 1.9 | Health endpoints. Web: `/api/health/live` checks only the process, `/api/health/ready` checks PostgreSQL and reports Redis. Worker: the same two on a small internal port, where Redis is required | `npm run test:integration -- health`: live stays 200 with PostgreSQL stopped. Ready turns 503 and recovers. With only Redis stopped, web ready is 200 and "degraded" |
| 1.10 | One Dockerfile with separate web and worker targets: compiled code, base images pinned by digest, non-root, read-only filesystem | `scripts/check-images.sh`: both run as a non-zero user ID with `--read-only`, and image history and files contain no `.env` or key |
| 1.11 | Web shutdown: confirm the container finishes active requests on SIGTERM | `scripts/check-web-shutdown.sh`: a slow request in flight during `docker stop` returns 200. Next.js should do this already, so this may need no app code |
| 1.12 | Full check with the built images, then update docs, ADRs, and `CLAUDE.md` | `scripts/smoke.sh`: start from empty volumes, migrate, run a workflow, approve it, and see it succeed. The end-to-end test passes against the containers |

ADRs written with the task they belong to: shutdown (1.8), readiness (1.9), dependency versions (1.2), image build (1.10).

### Assumptions to veto

- ASSUMPTION: starting limits are 60s per step, 1,024 output tokens per LLM call, and 20 steps per workflow. The pod grace period will be the step limit plus 15s.
- ASSUMPTION: existing workflows with more than 20 steps still run. The limit applies when a workflow is created or edited.
- ASSUMPTION: Prettier is the formatter. The first run will touch many files, so it gets its own commit.
- ASSUMPTION: integration tests use throwaway Compose containers on their own ports, never the development database.

### Milestone 1 acceptance

1. Run every proof above and show the real output, including failures.
2. Record K-01 to K-05 in `docs/ACCEPTANCE.md`, each with its test or manual check.
3. Quiz Jason on: liveness versus readiness, why Redis does not gate web readiness, at-least-once steps, why shutdown stops at a step boundary, and why images are pinned by digest.
4. Stop and wait for approval of Milestone 2.

## Milestone 2: Install

Covers K-06 to K-13 (K-14 is Milestone 4), K-20, and K-24. One task is one small commit, and the Milestone 1 checks keep passing.

| # | Task | Proof |
|---|---|---|
| 2.1 | A third image, `migrate`, holding only the migration tool, the migrations, and the demo data script | `scripts/check-images.sh` covers it: non-root, read-only, no secrets. `scripts/smoke.sh` migrates with it |
| 2.2 | Chart for web, worker, and the migration job: probes, requests, memory limits, disruption budgets, security contexts, existing Secrets only, and a values schema | `deploy/check-chart.sh`: lint passes, and each bad setting is rejected by name before anything is deployed |
| 2.3 | Bundled PostgreSQL and Redis with persistent data and `noeviction`, or external ones. Network policies around the bundled ones | Part of `deploy/check-chart.sh` and `deploy/check-install.sh` |
| 2.4 | HTTPS through Gateway API, HTTP redirect, and optional basic auth from an existing Secret | Part of `deploy/check-install.sh` |
| 2.5 | Local cluster scripts, in a namespace that enforces the "restricted" Pod Security level | `deploy/kind-up.sh`, then `deploy/check-install.sh`: a workflow succeeds over HTTPS, data survives deleting the database pods, other pods cannot reach the databases, and an install with external databases also works |
| 2.6 | CI lints the chart, installs it into a temporary cluster, and runs the same checks | The CI job on a pull request (needs a push, so Jason first) |
| 2.7 | `docs/INSTALL.md` for a customer's platform engineer, ADRs, and results | A fresh cluster built by following it |

### Assumptions to veto

- ASSUMPTION: the platform team installs the gateway controller, and the chart only creates routes on it. Cluster-wide software does not belong in an app chart.
- ASSUMPTION: migrations run as a Helm hook job: after the first install (the bundled database does not exist earlier) and before each upgrade. Milestone 3 tests this under load.
- ASSUMPTION: one Secret, created by the operator, holds every credential. The chart only knows its name.
- ASSUMPTION: no CPU limits. The requirement asks for memory limits only, and CPU limits slow a pod down even when the node is idle.

## Milestone 3: Operate

Covers K-15 to K-19 and audit finding F8. The Milestone 1 and 2 checks keep passing.

| # | Task | Proof |
|---|---|---|
| 3.1 | Recover runs that PostgreSQL says are unfinished but Redis has no job for (F8). Workers look for them regularly, and give up on a run with a clear error after 3 recoveries | `npm test -- recovery` and `npm run test:integration -- recovery`: a saved but never queued run finishes, a run with a live job is not queued twice, and a run that keeps crashing ends as failed |
| 3.2 | Refuse migrations the previous version cannot run with, such as dropping or renaming a column | `npm test -- migrations`, so also in CI: every migration passes, and each refused kind has a test |
| 3.3 | Upgrade under load, with a new migration, while a client starts and approves runs and polls health through the gateway | `deploy/check-upgrade.sh`: every accepted run finishes, no failed health check, one migration job. Three times (G-10) |
| 3.4 | Roll back a broken release, and survive a failed migration | `deploy/check-rollback.sh`: the site keeps answering, rollback finishes, a workflow succeeds. Three times |
| 3.5 | Back up PostgreSQL and restore it into a new cluster | `deploy/check-restore.sh`: identical data, a paused run can be approved, and a run that was queued at backup time finishes. Three times |
| 3.6 | `docs/OPERATIONS.md` (upgrade, rollback, backup, restore), ADRs, CI, results | The commands in the guide are the ones the checks run |

### Assumptions to veto

- ASSUMPTION: only PostgreSQL is backed up. Redis holds queue state that 3.1 rebuilds from PostgreSQL.
- ASSUMPTION: backup is a script that writes a file on the operator's machine, not a scheduled job in the chart. Where backups are kept, and how often they run, is the customer's choice.
- ASSUMPTION: the test's version B is version A plus one extra migration that exists only in the test.

## Milestone 4: Prove

Covers K-14 and K-25 to K-27. On 2026-12-26 Jason asked for the remaining milestones to be finished without approval stops, with design decisions made and recorded along the way, and **no money spent**.

| # | Task | Proof |
|---|---|---|
| 4.1 | Metrics from web and worker on internal ports, never through the gateway | `npm test -- metrics`: values are right, and no run data, prompt, or ID appears in a label |
| 4.2 | Chart: optional scrape config, alert rules, and Grafana dashboard. Optional worker autoscaling with KEDA | `deploy/check-chart.sh`: off by default, valid when on |
| 4.3 | Local Prometheus, Grafana, and KEDA | `deploy/check-monitoring.sh`: targets are up and every dashboard query returns data |
| 4.4 | Autoscaling on queue depth | `deploy/check-autoscale.sh`: workers grow under load, shrink after it, and no run is lost. Three times (G-10) |
| 4.5 | `docs/RUNBOOK.md`: six faults, each with symptoms, commands, fix, and how to confirm recovery | `deploy/check-runbook.sh`: injects each fault, waits for its alert, applies the documented fix, confirms recovery |
| 4.6 | Failure exercise with a fault chosen at random by a script | `docs/rca/`: a blameless root-cause analysis with a real timeline |

### Shared names

| Metric | Type and labels | From |
|---|---|---|
| `agentops_runs_finished_total` | counter: `status` (succeeded, failed) | worker |
| `agentops_step_duration_seconds` | histogram: `type`, `status` | worker |
| `agentops_step_retries_total` | counter: `type` | worker |
| `agentops_llm_requests_total` | counter: `outcome` (ok, transient_error, error, timeout) | worker |
| `agentops_run_recoveries_total` | counter | worker |
| `agentops_queue_jobs` | gauge: `state` (waiting, active, delayed, failed, paused) | web |
| `agentops_queue_unfinished_jobs` | gauge, no labels: waiting + active + delayed + paused | web |
| `agentops_dependency_up` | gauge: `dependency` (postgres, redis) | web |
| `agentops_redis_memory_used_bytes`, `agentops_redis_memory_max_bytes` | gauge | web |

| Alert | Runbook heading |
|---|---|
| `AgentOpsPodsNotStarting` | `#pods-not-starting` |
| `AgentOpsQueueStuck` | `#a-stuck-queue` |
| `AgentOpsDatabaseDown` | `#database-unavailable` |
| `AgentOpsRedisDown`, `AgentOpsRedisFull` | `#redis-full` (down is covered there too) |
| `AgentOpsLlmFailing` | `#llm-provider-failing` |
| `AgentOpsMigrationFailed` | `#a-failed-migration` |

### Assumptions to veto

- ASSUMPTION: queue metrics come from the web pods, because they must still be there when every worker is down. All web pods report the same number, so queries use `max`.
- ASSUMPTION: KEDA reads queue depth from the web metrics port, not from Redis. It then needs no Redis password and no hole in the database network policy (K-13).
- ASSUMPTION: the platform team installs Prometheus and KEDA, like the gateway controller. Both features are off by default.
- ASSUMPTION: workers scale between 2 and a maximum, never to zero, so a queued run never waits for a pod to start.

## Milestone 5: Ship

Covers K-21 to K-23 and G-16 to G-18.

| # | Task | Proof |
|---|---|---|
| 5.1 | Scan all images. Fix, accept with a reason, or mark not affected, for each high or critical finding | `app/scripts/check-vulnerabilities.sh`, also in CI: an undecided finding fails |
| 5.2 | Release workflow: images, software bill of materials, signatures, and the chart, to GitHub's free registry | The same steps run against a throwaway local registry, then the first real tag |
| 5.3 | Offline bundle | `deploy/check-offline.sh`: install and run a workflow in a cluster with no internet access |
| 5.4 | README, case study, demo script, and recorded install | Manual check against G-16 to G-18 |

## Checkpoints that need Jason first

- Pushing branches or opening pull requests (first needed in 1.3)
- Installing tools on the laptop: kind and Helm (approved and installed 2026-12-25)
- Publishing images or the chart (Milestone 5). Publishing is public and cannot be fully taken back
