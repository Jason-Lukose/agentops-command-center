# AgentOps on Kubernetes

## Purpose
For platform engineers who must run AI workflow software inside their own environment. It makes the existing AgentOps Command Center installable, upgradeable, and recoverable on any Kubernetes cluster.

## Current status
Milestone: all five built and in pull requests 1 to 5, merged in that order, 2026-12-26
Done: every task in `PLAN.md`, except recording the demo (5.4). Release 0.1.0 is published and signed
Next: the design quizzes, then the videos. Tag a release only with Jason's OK: it publishes for good
Only Jason can do: the demo and the upgrade, rollback, and restore videos, an install by someone else, and debugging a failing pod live
Deferred by Jason: the design quizzes for each milestone, until the end
Known issues: steps can repeat after a crash (ADRs 0002 and 0007). A failed migration can be half applied (`docs/OPERATIONS.md`)

## Commands
Run from `app/`.

- Run everything in containers: `docker compose --profile app up --build`
- Setup for development: `cp .env.example .env && docker compose up -d --wait && npm install && npm run db:generate && npx prisma migrate dev && npm run db:seed`
- Run for development: `npm run dev` and, in a second terminal, `npm run worker`
- Test: `npm test`, `npm run test:integration` (needs Docker), `./scripts/smoke.sh` (port 3000, or set `PORT`)
- Images: `./scripts/check-images.sh`, then `./scripts/check-web-shutdown.sh`
- Local Kubernetes, from the repo root: `deploy/kind-up.sh`, then `deploy/check-install.sh` and `deploy/check-external.sh`. Then `deploy/check-upgrade.sh`, `deploy/check-rollback.sh`, and `deploy/check-restore.sh`, one at a time. Remove with `kind delete cluster --name agentops`
- Monitoring and autoscaling, on that cluster: `deploy/monitoring-up.sh`, then `deploy/check-monitoring.sh`, `deploy/check-autoscale.sh`, and `deploy/check-runbook.sh` (about 35 minutes)
- Failure exercise: `deploy/exercise.sh start`, then `reveal` and `end`
- Chart only, no cluster: `deploy/check-chart.sh`
- Vulnerabilities: `app/scripts/check-vulnerabilities.sh`
- Offline bundle: `deploy/bundle.sh`, tested by `deploy/check-offline.sh`
- End to end, with the app running: `npm run test:e2e`
- Lint: `npm run lint && npm run typecheck && npm run format:check`
- Benchmark: none yet
- Tear down: `docker compose --profile app down` (adding `-v` deletes the local database)

## Architecture
- **Web and API:** Next.js in `app/src/app`. Saves a run to PostgreSQL, then queues its ID in Redis.
- **Worker:** `app/src/worker/index.ts` takes the job and calls `app/src/lib/runner.ts`, which runs each step and saves its result.
- **Queue:** BullMQ, in `app/src/lib/queue.ts`.
- **LLM providers:** `app/src/lib/providers`, mock by default.
- **Recovery:** `app/src/lib/recovery.ts` queues unfinished runs whose job is missing.
- **Data:** PostgreSQL through Prisma, in `app/prisma`. It is the source of truth; Redis holds only queue state.
- **Startup:** `app/src/lib/config.ts` validates settings. The web calls it from `app/src/instrumentation.ts`.
- **Health:** web in `app/src/app/api/health`, worker in `app/src/worker/healthServer.ts` (port 8081).
- **Logs:** `app/src/lib/logger.ts`. Its field list is closed on purpose, so do not add a field for prompts or run data.
- **Metrics:** worker counters in `app/src/lib/metrics.ts`, web gauges in `app/src/lib/metricsServer.ts` (port 9464). Labels come from fixed lists, never run data.
- **Limits:** `app/src/lib/limits.ts`.
- **Images:** `app/Dockerfile`, targets `web`, `worker`, and `migrate`. **CI:** `.github/workflows/ci.yml`. **Release:** `.github/workflows/release.yml` and `deploy/release.sh`.
- **Helm chart:** `deploy/chart`, with every setting checked by `values.schema.json`. Migrations are the hook job in `templates/migrate.yaml`. Alerts, dashboard, and autoscaling are optional and off by default. Guides: `docs/INSTALL.md`, `docs/OPERATIONS.md`, `docs/RUNBOOK.md`.

## Rules that must never break
- The original 135 tests stay green. (Starting point)
- Liveness checks only the process. Readiness checks required dependencies. (K-02)
- SIGTERM never loses a run. The worker stops at a step boundary and returns the job to the queue. (K-03, K-17)
- Missing or invalid configuration stops startup with a clear error. (K-04)
- Never log secrets, API keys, or prompts. (K-05)
- Containers run as non-root from pinned images. (K-01)
- The chart references existing Secrets. Real secrets never go in values files or Git. (K-10, G-05)
- Redis persists its data and uses `noeviction`. (K-11)
- Migrations run in one controlled job, and old and new app versions can run together. (K-15, K-16)
- A backup counts only after it has been restored into a fresh cluster. (K-19)
- Metrics are never served through the gateway. (ADR 0009)
- Every high or critical finding in an image has a decision, with an expiry date if accepted. (K-21)
- Every LLM workflow has a token limit, a timeout, and a maximum step count. (G-15)
- Synthetic data only. (G-06)
- No new product features, service mesh, multi-cluster setup, or custom operator. (Out of scope)

## Conventions
- Work one milestone at a time. At the end, run the acceptance checks, show the real output, quiz Jason on the design, and stop for approval.
- Small commits with clear messages. Do not commit code Jason cannot explain. (G-08)
- API errors use `ApiError` and `withErrorHandling` in `app/src/lib/errors.ts`.
- Unit tests live in `__tests__` folders beside the code. Tests needing real services live in `app/integration`.
- Log with `log` from `logger.ts`, never `console`.
- Pin GitHub Actions to a full commit SHA and base images to a digest.
- Every MUST maps to a test or a written check in `docs/ACCEPTANCE.md`. (G-04)
- Save benchmarks in `docs/results/` with date, commit, hardware, command, and raw output. (G-09)

## Decisions
- [0001 Dependency versions](docs/adr/0001-dependency-versions.md)
- [0002 Worker shutdown](docs/adr/0002-worker-shutdown.md)
- [0003 Readiness](docs/adr/0003-readiness.md)
- [0004 Container images](docs/adr/0004-container-images.md)
- [0005 Migration job](docs/adr/0005-migration-job.md)
- [0006 Chart boundaries](docs/adr/0006-chart-boundaries.md)
- [0007 Run recovery](docs/adr/0007-run-recovery.md)
- [0008 Upgrades, rollbacks, and backups](docs/adr/0008-upgrade-and-recovery.md)
- [0009 Monitoring and autoscaling](docs/adr/0009-monitoring-and-autoscaling.md)
- [0010 Supply chain](docs/adr/0010-supply-chain.md)
- Agreed on 2026-12-25: see "Decisions made by Jason" in `PLAN.md`
- Original app decisions: `docs/DECISIONS.md`

## Measured results
Never write an estimate here. Local one-node cluster, mock provider, three rounds unless noted:

- Upgrade under load, 2026-12-26: 21 to 22 s, 0 of 59 runs lost, 0 of 510 health checks failed ([raw output](docs/results/2026-12-26-milestone-4.md))
- Autoscaling 2 to 6 workers: median 9 s, 0 of 269 runs lost, 0 of 1,688 health checks failed (same file)
- Rollback of a release that cannot start: 1 s or less, because the old pods keep serving ([raw output](docs/results/2026-12-25-milestone-3.md))
- Restore of a 0.2 MB backup: 19 s, or 73 s (median) starting from no cluster (same file)

---

# Operating rules from the original project kit

These still apply. For the Kubernetes work, `PLAN.md` replaces `tasks/NEXT_ACTIONS.md` as the work queue, major decisions go in `docs/adr/`, and the milestone approval stops above replace the auto-advancing `/start-project` loop. Kubernetes, CI, autoscaling, and Grafana are required by the project, so the anti-overbuilding rules do not block them.

## Prime directives

1. **MVP first, always.** Build the smallest thing that proves the core value. Everything else goes to `tasks/BACKLOG.md` under "Post-MVP".
2. **Docs are the source of truth.** Before doing work, read the relevant files in `docs/` and `tasks/`. After doing work, update them. If code and docs disagree, flag it and fix the docs.
3. **One task at a time.** Pull from `tasks/NEXT_ACTIONS.md`, finish it (code + tests + doc update), then stop or pull the next.
4. **Ask only critical questions.** If a decision is reversible and low-stakes, make a reasonable assumption, record it in `docs/DECISIONS.md`, and keep moving. Only stop for the human checkpoints below.
5. **Never require a specific model.** All prompts and workflows here must run on Opus or Sonnet. Do not reference unavailable models.

## Human checkpoints — STOP and ask the user before:

- Signing up for or enabling any **paid service** (or anything with a credit card / free-trial-that-converts)
- **Public deployment** (making anything reachable on the internet)
- Adding **external API usage** (new third-party API, new API key)
- **Major scope changes** (adding/removing MVP features after scope lock)
- **Auth decisions** (adding auth, choosing a provider, changing auth model)
- **Database changes** that migrate or delete existing data, or switch database engines
- **Destructive file operations** (deleting directories, force-push, dropping tables, overwriting user data)

When a checkpoint triggers, state: what you want to do, why, cost/risk, and the alternative. Then wait.

## How the loop runs

The normal way to use this kit is a single command: **`/start-project <idea>`**. That command is an orchestrator — it runs the whole 16-phase loop itself, auto-advancing between phases and pausing ONLY at the human checkpoints above. It does this by **delegating each phase to the matching subagent via the Task tool**; each subagent in `.claude/agents/` carries its own model in frontmatter (Opus for planning/review/security, Sonnet for implementation/tests/docs), so the correct model runs each phase automatically — the user never switches models mid-loop. Run the orchestrator on Opus for best planning/review quality.

The individual slash commands remain for running one phase manually or resuming a specific step, but they are the exception, not the default flow.

## Model routing

When delegating to subagents, their frontmatter model applies automatically. When working directly (no delegation), check which model is running and route accordingly:

| Work | Model | How |
|---|---|---|
| Intake, requirements, architecture, MVP scope lock | **Opus** | `/start-project`, `/plan-project` |
| Security review, ship/no-ship, major refactor plans, hard bugs | **Opus** | `/ship-check`, `/review`, escalated `/debug` |
| Implementation, tests, UI, APIs, migrations, routine refactors | **Sonnet** | `/build-next`, `/debug`, `/refactor` |
| Normal debugging, doc updates | **Sonnet** | `/debug`, `/update-docs` |
| Formatting, changelog cleanup, summaries | **Haiku** (if available, else Sonnet) | `/update-docs` |

Inside the orchestrator, Opus-level work is handled by delegating to the Opus-tagged subagent — no model switch needed. If you are working directly on Sonnet (not via the orchestrator) and hit Opus-level work (architecture change, security decision, a bug that survived 3 fix attempts), delegate it to the relevant Opus subagent, or tell the user to rerun with Opus.

## Anti-Overbuilding Rules (hard prohibitions)

Do NOT, unless the user explicitly overrides in writing:

1. **No microservices.** One deployable unit until the MVP has real users and a measured reason to split.
2. **No premature auth complexity.** MVP default: no auth, or the simplest possible option (single shared password, or one managed provider with email magic link). No roles/permissions systems until a feature requires them.
3. **No unused dashboards.** No admin panels, analytics screens, or settings pages that no MVP user story requires.
4. **No extra AI agents/features** beyond what the MVP user story needs. One model call that works beats an agent swarm that doesn't.
5. **No speculative scaling.** No caching layers, queues, read replicas, CDNs, or sharding for imagined load. Handle the load you have.
6. **No abstract repository/service layers** before there are at least two real implementations. Call the database directly until it hurts.
7. **No complex CI/CD before the app works locally.** Local run + tests first; a single deploy script second; pipelines later.
8. **No paid tools before a free/manual path is tested.** Prove the workflow manually or on a free tier first (this is also a human checkpoint).
9. **No rewriting large parts of the codebase without a diagnosis.** Every refactor or rewrite starts with a written problem statement in `docs/DECISIONS.md` and follows `prompts/REFACTOR_LOOP.md`.

When tempted to violate one, write the temptation into `tasks/BACKLOG.md` under "Post-MVP" instead.

## Working conventions

- **Definition of done** for any task: code written, tests pass locally, error paths handled, relevant doc updated, entry added to `docs/CHANGELOG.md`, task checked off in `tasks/`.
- **Debugging** follows `prompts/DEBUG_LOOP.md`: reproduce → isolate layer → inspect → hypothesize → smallest safe fix → regression test → log in `tasks/BUGS.md`.
- **Decisions**: any non-obvious choice (library, pattern, tradeoff) gets a one-line entry in `docs/DECISIONS.md` with date and rationale.
- **Secrets**: never commit secrets. Use `.env` + `.env.example`. Add `.env` to `.gitignore` immediately when a project starts.
- **Assumption marking**: when assuming, write `ASSUMPTION:` in the doc so the user can scan and veto.

## File map (read before phase work)

- Loop spec & quality gates: `prompts/MASTER_AGENTIC_LOOP.md`
- Phase prompts: `prompts/*.md`
- Project state: `docs/PROJECT_BRIEF.md`, `docs/REQUIREMENTS.md`, `docs/ARCHITECTURE.md`
- Work queue: `tasks/NEXT_ACTIONS.md` → `tasks/SPRINT_PLAN.md` → `tasks/BACKLOG.md`
