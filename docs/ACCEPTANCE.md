# Acceptance checks

Every MUST maps to an automated test or a written manual check (G-04).
Status is **Passed** only when the check has been run. Evidence links to the output or names the commit.
SHOULD and COULD items are listed too, for a complete picture.

| ID | Requirement | Milestone | Check | Status |
|---|---|---|---|---|
| K-01 | Separate web and worker from pinned, non-root images | 1 | `scripts/check-images.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-1.md) |
| K-02 | Liveness checks the process, readiness checks dependencies | 1 | `integration/health.itest.ts` | **Passed** [2026-12-25](results/2026-12-25-milestone-1.md) |
| K-03 | Graceful SIGTERM for web and worker | 1 | `integration/shutdown.itest.ts`, `scripts/check-web-shutdown.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-1.md) |
| K-04 | Configuration validated at startup | 1 | `config.test.ts`; processes started without settings (1.4) | **Passed** [2026-12-25](results/2026-12-25-milestone-1.md) |
| K-05 | Structured JSON logs, no secrets or prompts | 1 | `logger.test.ts`; `scripts/smoke.sh` checks the shared request ID | **Passed** [2026-12-25](results/2026-12-25-milestone-1.md) |
| K-06 | One helm install produces a working system | 2 | `deploy/check-install.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-2.md) |
| K-07 | Bundled and external databases | 2 | `deploy/check-install.sh` (bundled), `deploy/check-external.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-2.md) |
| K-08 | Values schema rejects invalid settings | 2 | `deploy/check-chart.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-2.md) |
| K-09 | Requests, limits, probes, budgets, security contexts | 2 | `deploy/check-install.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-2.md) |
| K-10 | Existing Secrets only | 2 | `deploy/check-chart.sh`, `deploy/check-install.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-2.md) |
| K-11 | Persistent data, Redis noeviction | 2 | `deploy/check-install.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-2.md) |
| K-12 | HTTPS through Gateway API | 2 | `deploy/check-install.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-2.md) |
| K-13 | Only app pods reach the bundled databases | 2 | `deploy/check-install.sh`, with an app pod as the control | **Passed** [2026-12-25](results/2026-12-25-milestone-2.md) |
| K-14 | Workers scale on queue depth (SHOULD) | 4 | `deploy/check-autoscale.sh` | **Passed** [2026-12-26](results/2026-12-26-milestone-4.md) |
| K-15 | Migrations as one controlled job | 3 | `deploy/check-upgrade.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-3.md) |
| K-16 | Old and new versions run together, safe rollback documented | 3 | `migrations.test.ts`, `deploy/check-upgrade.sh`; [OPERATIONS.md](OPERATIONS.md) | **Passed** [2026-12-25](results/2026-12-25-milestone-3.md) |
| K-17 | Upgrade during active runs without losing one | 3 | `deploy/check-upgrade.sh`, `integration/recovery.itest.ts` | **Passed** [2026-12-25](results/2026-12-25-milestone-3.md) |
| K-18 | Roll back a broken release | 3 | `deploy/check-rollback.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-3.md) |
| K-19 | Backup restored into a fresh cluster | 3 | `deploy/check-restore.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-3.md) |
| K-20 | CI lints, installs, and smoke-tests the chart | 2 | CI job `install test` | **Passed** 2026-12-25, [CI run](https://github.com/Jason-Lukose/agentops-command-center/actions/runs/51888687796) |
| K-21 | Image scanning with a decision per finding | 5 | `app/scripts/check-vulnerabilities.sh`, also in CI; [VULNERABILITIES.md](VULNERABILITIES.md) | **Passed** [2026-12-26](results/2026-12-26-milestone-5.md) |
| K-22 | Published chart, bill of materials, signed images (SHOULD) | 5 | `.github/workflows/release.yml`; `deploy/release.sh` against a local registry | Rehearsed locally [2026-12-26](results/2026-12-26-milestone-5.md). **Not published**: needs a release tag |
| K-23 | Offline bundle installed without internet (COULD) | 5 | `deploy/check-offline.sh` | **Passed** [2026-12-26](results/2026-12-26-milestone-5.md) |
| K-24 | INSTALL.md | 2 | Manual: every command in the guide run on an empty cluster | **Passed** [2026-12-25](results/2026-12-25-milestone-2.md) |
| K-25 | RUNBOOK.md | 4 | `deploy/check-runbook.sh`: injects each fault, waits for its alert, applies the fix, starts a new run | **Passed** [2026-12-26](results/2026-12-26-milestone-4.md) |
| K-26 | Failure exercise and root-cause analysis | 4 | `deploy/exercise.sh`; [RCA](rca/2026-12-26-redis-full.md) | **Passed** [2026-12-26](results/2026-12-26-milestone-4.md) |
| K-27 | Grafana dashboard, alerts linked to the runbook (SHOULD) | 4 | `deploy/check-monitoring.sh`, `deploy/test/alerts.test.yaml` | **Passed** [2026-12-26](results/2026-12-26-milestone-4.md) |
| G-01 | CLAUDE.md current at each milestone | all | Manual: read against the code at milestone end | **Passed** 2026-12-26 |
| G-02 | Runs from a clean clone with one documented command | 1 | `scripts/smoke.sh`; README quick start in a fresh clone (1.1) | **Passed** [2026-12-25](results/2026-12-25-milestone-1.md) |
| G-03 | CI on every pull request | 1 | CI run on a pull request | **Passed** 2026-12-25, [CI run](https://github.com/Jason-Lukose/agentops-command-center/actions/runs/51849723800) |
| G-04 | Every MUST has a check | all | This file | **Passed** 2026-12-26 |
| G-05 | No secrets in Git, scanner in CI | 1 | gitleaks job | **Passed** 2026-12-25, [CI run](https://github.com/Jason-Lukose/agentops-command-center/actions/runs/51849723800) |
| G-06 | Synthetic data only | all | Manual: all runs come from the seed data and `deploy/test/load.mjs` | **Passed** 2026-12-26 |
| G-07 | ADRs for major choices | all | Manual: [docs/adr/](adr/), 0001 to 0010 | **Passed** 2026-12-26 |
| G-08 | Small commits that Jason can explain | all | Manual: commit history, then the design quizzes | Pending: quizzes are deferred to the end |
| G-09 | Results saved with commit, hardware, command, raw output | all | Manual: [docs/results/](results/) | **Passed** 2026-12-26 |
| G-10 | Timed tests run three times | 3, 4 | Manual: every round is listed, not the best. Three samples are too few for p95 | **Passed** 2026-12-26, without p95 |
| G-11 | Baseline before claiming an improvement | all | Manual: no speed-up is claimed | Not applicable |
| G-12 | Held-out test set for AI features | all | No AI feature or prompt was added | Not applicable |
| G-13 | Free by default, costs listed in the README | 5 | Manual: [README](../README.md#cost) | **Passed** 2026-12-26 |
| G-14 | Budget alert before cloud resources | all | No cloud resource was created | Not applicable |
| G-15 | LLM token limit, timeout, maximum steps | 1 | `limits.test.ts` | **Passed** [2026-12-25](results/2026-12-25-milestone-1.md) |
| G-16 | README contents | 5 | Manual: problem, demo, diagram, quick start, results, limitations | **Passed** 2026-12-26 |
| G-17 | Recorded 3 to 5 minute demo | 5 | Manual: script in [DEMO.md](DEMO.md) | **Pending:** Jason records it |
| G-18 | One-page case study (SHOULD) | 5 | Manual: [CASE_STUDY.md](CASE_STUDY.md) | **Passed** 2026-12-26 |

## Definition of done

| Item | Status |
|---|---|
| All original tests still pass, and the install test passes in CI | Done for Milestones 1 to 3, [CI run](https://github.com/Jason-Lukose/agentops-command-center/actions/runs/51899415175). Milestones 4 and 5 need a push |
| Someone else installs it using only `INSTALL.md` | **Open** |
| Upgrade, rollback, and restore shown on video | **Open** |
| Jason can debug a failing pod live | **Open.** `deploy/exercise.sh` is good practice |
