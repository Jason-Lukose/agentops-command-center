# Install AgentOps without internet access

This bundle holds AgentOps for one processor architecture (it is in the file name). Before you unpack it, check the archive: `shasum -a 256 -c <archive>.sha256`. The checksum tells you the file arrived whole. It does not prove who made it, so get both files from a source you trust.

## What you need

- A Kubernetes cluster, 1.34 or newer, with a network plugin that enforces network policies and a default storage class.
- A container registry the cluster can pull from.
- On the computer you install from: `docker`, `helm` 4, and `kubectl`. They are not in the bundle.

## Install

1. Create the namespace and Secrets, as in step 3 of `docs/INSTALL.md`.
2. Copy `values-demo.yaml` to `my-values.yaml` and change the hostname and Secret names.
3. Log in to your registry with `docker login`, then run:

```bash
./install.sh --registry registry.internal/agentops --gateway --values my-values.yaml
```

Leave out `--gateway` if the cluster already has a Gateway API controller. If your cluster needs a password to pull, set `images.pullSecrets` in your values. The `--gateway` images have no setting for that here, so their repository must allow pulls without one.

`install.sh` writes `agentops-images.yaml`, which pins every image to your registry by digest. Keep it, and pass it to every later `helm upgrade` with another `-f`.

## Afterwards

- **Upgrades, backups, and restores:** `docs/OPERATIONS.md`, with `deploy/backup.sh` and `deploy/restore.sh`. They also need `jq`.
- **When something breaks:** `docs/RUNBOOK.md`. In both guides, set `CHART` to the chart file in `charts/`.
- **Alerts** link to the runbook on GitHub. Host a copy inside your network and set `monitoring.runbookUrl` to its address.

## In the bundle

The chart for AgentOps and for Envoy Gateway, the web, worker, and migrate images, PostgreSQL, Redis, the gateway controller and its proxy, `SHA256SUMS`, the guides for installing, operating, and fixing it, the backup and restore scripts, the known vulnerabilities and what was decided about each, and the commit it was built from in `COMMIT`. The rate limit service is not included, because the chart does not use it.
