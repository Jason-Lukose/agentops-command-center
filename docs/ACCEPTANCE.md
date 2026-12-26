# Acceptance checks

Every MUST maps to an automated test or a written manual check (G-04).
Status is **Passed** only when the check has been run. Evidence links to the output or names the commit.
Rules G-09 to G-14 and G-16 to G-17 are added in the milestone that first needs them.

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
| K-15 | Migrations as one controlled job | 3 | `deploy/check-upgrade.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-3.md) |
| K-16 | Old and new versions run together, safe rollback documented | 3 | `migrations.test.ts`, `deploy/check-upgrade.sh`; [OPERATIONS.md](OPERATIONS.md) | **Passed** [2026-12-25](results/2026-12-25-milestone-3.md) |
| K-17 | Upgrade during active runs without losing one | 3 | `deploy/check-upgrade.sh`, `integration/recovery.itest.ts` | **Passed** [2026-12-25](results/2026-12-25-milestone-3.md) |
| K-18 | Roll back a broken release | 3 | `deploy/check-rollback.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-3.md) |
| K-19 | Backup restored into a fresh cluster | 3 | `deploy/check-restore.sh` | **Passed** [2026-12-25](results/2026-12-25-milestone-3.md) |
| K-20 | CI lints, installs, and smoke-tests the chart | 2 | CI job `install test` | **Passed** 2026-12-25, [CI run](https://github.com/Jason-Lukose/agentops-command-center/actions/runs/51888687796) |
| K-21 | Image scanning with a decision per finding | 5 | To be defined | Pending |
| K-24 | INSTALL.md | 2 | Manual: every command in the guide run on an empty cluster | **Passed** [2026-12-25](results/2026-12-25-milestone-2.md) |
| K-25 | RUNBOOK.md | 4 | To be defined | Pending |
| K-26 | Failure exercise and root-cause analysis | 4 | To be defined | Pending |
| G-01 | CLAUDE.md current at each milestone | all | manual check at milestone end | Pending |
| G-02 | Runs from a clean clone with one documented command | 1 | `scripts/smoke.sh`; README quick start in a fresh clone (1.1) | **Passed** [2026-12-25](results/2026-12-25-milestone-1.md) |
| G-03 | CI on every pull request | 1 | CI run on a pull request | **Passed** 2026-12-25, [CI run](https://github.com/Jason-Lukose/agentops-command-center/actions/runs/51849723800) |
| G-05 | No secrets in Git, scanner in CI | 1 | gitleaks job | **Passed** 2026-12-25, [CI run](https://github.com/Jason-Lukose/agentops-command-center/actions/runs/51849723800) |
| G-07 | ADRs for major choices | all | docs/adr/ | Pending |
| G-15 | LLM token limit, timeout, maximum steps | 1 | `limits.test.ts` | **Passed** [2026-12-25](results/2026-12-25-milestone-1.md) |
