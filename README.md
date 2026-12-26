# AgentOps on Kubernetes

Many companies must run AI software inside their own network. They need an install, an upgrade, and a rollback that work without the vendor in the room.

This project takes a finished app, [AgentOps Command Center](app/README.md), and packages it the way a vendor would ship it to such a customer: one Helm chart, no lost work during an upgrade, tested backups, alerts that link to a runbook, and a signed release process.

![A workflow runs, waits for a person to approve, and finishes](app/docs/demo.gif)

The app runs multi-step AI workflows, pauses them for human approval, and records what every step did. It uses a mock AI provider by default, so nothing here needs an API key or costs money.

## Quick start

**On Kubernetes, on your laptop.** Needs Docker, [kind](https://kind.sigs.k8s.io), kubectl, and Helm 4:

```bash
deploy/kind-up.sh
```

This builds the images, creates a local cluster, and installs the app over HTTPS behind a password. It prints the address and where the login is. Remove it with `kind delete cluster --name agentops`.

**Without Kubernetes.** Needs only Docker. Then open <http://localhost:3000>:

```bash
cd app && docker compose --profile app up --build
```

**In your own cluster:** [docs/INSTALL.md](docs/INSTALL.md).

## Architecture

```mermaid
flowchart LR
  user([Browser]) -->|HTTPS| gw[Gateway]
  gw --> web[Web and API]
  web -->|saves the run| pg[(PostgreSQL)]
  web -->|queues its ID| redis[(Redis)]
  redis --> worker[Workers]
  worker -->|saves every step| pg
  worker --> llm[LLM provider<br/>mock by default]
  migrate[Migration job] --> pg
  prom[Prometheus] -.->|metrics| web
  prom -.-> worker
  prom --> graf[Grafana]
  keda[KEDA] -.->|queue depth| web
  keda -.->|scales| worker
```

- **PostgreSQL is the source of truth.** Redis holds only the queue. If a job is lost, a worker finds the unfinished run and queues it again.
- **A stopping worker finishes its step** and hands the run to another worker.
- **Database changes run in one job** before new pods start, and must work with the previous version.
- Prometheus, Grafana, and KEDA are optional and off by default.

## Measured results

One laptop (Apple M5 Pro), a one-node cluster, and the mock AI provider, 2026-12-26. Each figure links to its raw output.

| Test | Result |
|---|---|
| [Three upgrades while work is running](docs/results/2026-12-26-milestone-4.md), each with a database change | 21 to 22 s, **0 of 59 runs lost**, 0 of 510 health checks failed |
| [Three load bursts](docs/results/2026-12-26-milestone-4.md) of 50 runs | 2 to 6 workers in 7 to 17 s and back, 0 of 269 runs lost |
| [A release that cannot start](docs/results/2026-12-25-milestone-3.md) | Healthy 1 s after the rollback command, because the old version never stopped serving |
| [Backup restored into an empty cluster](docs/results/2026-12-25-milestone-3.md) | 71 to 75 s including the cluster, for a 0.2 MB database |
| [Seven injected faults](docs/results/2026-12-26-milestone-4.md) | Each raised its alert, and the runbook's fix worked |
| [A fault picked at random by a script](docs/rca/2026-12-26-redis-full.md) | 3 min 32 s from fault to recovery, no run lost |

![Grafana during three load bursts: queue depth, step duration, retries, and AI provider errors](docs/images/grafana.png)

The AI provider errors are the mock's, which fails some calls on purpose to exercise retries.

## Documents

| For | Read |
|---|---|
| Installing | [INSTALL.md](docs/INSTALL.md), [offline bundle](deploy/offline/README.md), [checking signatures](docs/VERIFY.md) |
| Running | [OPERATIONS.md](docs/OPERATIONS.md) (upgrade, rollback, backup, restore), [RUNBOOK.md](docs/RUNBOOK.md) (when something breaks) |
| Security | [VULNERABILITIES.md](docs/VULNERABILITIES.md) |
| Why it is built this way | [Case study](docs/CASE_STUDY.md), [decision records](docs/adr/) |
| Proof | [ACCEPTANCE.md](docs/ACCEPTANCE.md), [raw results](docs/results/) |

## Known limitations

- **Steps can run twice.** If a worker is killed outright, the step it was on runs again.
- **The app has no user accounts.** Access control is one shared password at the gateway.
- **The bundled databases are for demos.** One pod each, no failover. Use your own for anything real.
- **Rollback is safe for one version back.** Going further needs a backup.
- **Tested on one-node clusters with the mock provider.** Not on multi-node clusters, large databases, or a paid AI provider in Kubernetes.
- **No release is published yet.** The signed release process has only been rehearsed against a local registry.
- **Nobody outside the project has installed it yet** using only INSTALL.md.

## Cost

$0. Everything runs locally or on free tiers: GitHub Actions and GitHub's container registry are free for public repositories. Two things could cost money if you choose them: a paid LLM provider (`provider.mode: live`) and a cloud cluster. Neither is used here.
