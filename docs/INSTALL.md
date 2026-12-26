# Install AgentOps on Kubernetes

For a platform engineer installing AgentOps in their own cluster. To try it on a laptop instead, run `deploy/kind-up.sh`, which does all of this in a local cluster.

## What you need

| | |
|---|---|
| Kubernetes | 1.34 or newer. Tested on 1.36 |
| Tools | `kubectl`, Helm 4, Docker, `openssl` |
| Gateway | A Gateway API controller. Tested with Envoy Gateway 1.10.1. Password login needs Envoy Gateway |
| Network | A network plugin that enforces network policies. Without one, they are silently ignored |
| Storage | A default storage class, if you use the bundled databases |
| Access | Permission to create a namespace. Installing the gateway controller needs cluster admin |

**Size, with the default settings:**

| | CPU requested | Memory requested | Memory limit | Disk |
|---|---|---|---|---|
| Web, 2 pods | 0.2 | 384 Mi | 1 Gi | |
| Worker, 2 pods | 0.2 | 256 Mi | 768 Mi | |
| Bundled databases | 0.15 | 384 Mi | 896 Mi | 6 Gi |
| **Total** | **0.55** | **1 Gi** | **2.6 Gi** | **6 Gi** |

Each worker pod runs one workflow at a time. Add worker replicas to run more at once. These are starting values and have not been load-tested.

## 1. Build and push the images

Build them into a registry your cluster can pull from. For a published release, skip this step and follow [VERIFY.md](VERIFY.md), which downloads the chart as a file and checks the signatures. That chart already names every image by digest. For a cluster without internet access, use the [offline bundle](../deploy/offline/README.md). If your cluster's processors differ from your computer's, add `--platform linux/amd64` (or `linux/arm64`).

```bash
export REGISTRY=registry.example.com/agentops
export VERSION=0.1.0
for name in web worker migrate; do
  docker build --target $name --tag $REGISTRY/agentops-$name:$VERSION app
  docker push $REGISTRY/agentops-$name:$VERSION
done
```

## 2. Install the gateway controller

Skip this if the cluster already has one.

```bash
helm install eg oci://docker.io/envoyproxy/gateway-helm --version v1.10.1 \
  --namespace envoy-gateway-system --create-namespace --wait
kubectl apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata: { name: eg }
spec: { controllerName: gateway.envoyproxy.io/gatewayclass-controller }
EOF
```

## 3. Create the namespace and Secrets

The chart never creates a Secret. It only refers to these by name.

```bash
kubectl create namespace agentops
kubectl label namespace agentops pod-security.kubernetes.io/enforce=restricted
```

**Database passwords.** Use letters and digits only, because they become part of a URL.

```bash
kubectl -n agentops create secret generic agentops-secrets \
  --from-literal=postgres-password="$(openssl rand -hex 24)" \
  --from-literal=redis-password="$(openssl rand -hex 24)"
```

**Certificate** for your hostname:

```bash
kubectl -n agentops create secret tls agentops-tls --cert=tls.crt --key=tls.key
```

**Login.** AgentOps has no login of its own, so without this anyone who reaches the address can use it. Pick a user name; the command asks for the password.

```bash
read -rs PASSWORD
echo "admin:{SHA}$(printf %s "$PASSWORD" | openssl dgst -binary -sha1 | base64)" > .htpasswd
kubectl -n agentops create secret generic agentops-users --from-file=.htpasswd
rm .htpasswd
```

SHA-1 is the only format Envoy Gateway accepts here, and it is weak if the Secret leaks. Use a long random password.

## 4. Write your values file

Save as `my-values.yaml`. Every setting is explained in [`deploy/chart/values.yaml`](../deploy/chart/values.yaml). Never put a password in this file. For a published release, leave out `images`.

```yaml
existingSecret: agentops-secrets
demoData: true # Two sample workflows, so you can test the install
images:
  web: { repository: registry.example.com/agentops/agentops-web }
  worker: { repository: registry.example.com/agentops/agentops-worker }
  migrate: { repository: registry.example.com/agentops/agentops-migrate }
gateway:
  hostname: agentops.example.com
  tlsSecret: agentops-tls
  basicAuth: { enabled: true, existingSecret: agentops-users }
```

### Your own PostgreSQL and Redis

Recommended for anything beyond a demo. The bundled databases have no failover and no backups.

```yaml
postgresql: { enabled: false }
redis: { enabled: false }
```

Then put these keys in `agentops-secrets` instead of the two passwords:

- `database-url`: `postgresql://user:password@host:5432/database`. Tested with PostgreSQL 16. The user must be allowed to create tables.
- `redis-url`: `redis://:password@host:6379`, or `rediss://` for TLS. Tested with Redis 8.2. **Redis must use `maxmemory-policy noeviction`,** or it can silently delete queued work.

### A real LLM provider

The default provider is a mock that calls nothing. To use an OpenAI-compatible one, add the key `llm-api-key` to `agentops-secrets` and set the following. **This can cost money.**

```yaml
provider: { mode: live, baseUrl: https://llm.example.com/v1, model: model-name }
```

## 5. Install

`CHART` is the chart to install: `deploy/chart` if you built the images, or the file you downloaded for a published release, such as `agentops-0.1.0.tgz`.

```bash
CHART=deploy/chart
helm upgrade --install agentops "$CHART" -n agentops -f my-values.yaml --wait --timeout 15m
```

Most of the time goes to downloading images. If it times out or fails, fix the cause and run the same command again. It continues where it stopped.

A wrong setting stops here, before anything is created, with a message that names it.

## 6. Check that it works

```bash
kubectl -n agentops get pods
kubectl -n agentops get gateway agentops
```

Every pod should be `Running` and ready, and `agentops-migrate` should be `Completed`. Point your hostname's DNS at the gateway's address, open the site, and choose **Run demo workflow**. The run stops for your approval, then succeeds.

## Monitoring and autoscaling

Both are optional and off by default. To try them on the local cluster, run `deploy/monitoring-up.sh`.

**Monitoring** needs Prometheus Operator, for example from kube-prometheus-stack, and kube-state-metrics. Add this to `my-values.yaml` and upgrade:

```yaml
monitoring:
  enabled: true
  labels: { release: monitoring } # whatever label your operator selects on
```

You get a Grafana dashboard and seven alerts. Each alert links to its entry in [RUNBOOK.md](RUNBOOK.md). Sending alerts to a person is up to your Alertmanager.

**Autoscaling** needs KEDA 2.17 or newer. Tested with 2.21. On a **running** release, first hand over the current worker count, or Kubernetes drops to one worker until KEDA reacts:

```bash
WORKERS=$(kubectl -n agentops get deployment agentops-worker -o jsonpath='{.spec.replicas}')
printf '{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"agentops-worker"},"spec":{"replicas":%s}}' "$WORKERS" \
  | kubectl -n agentops apply --server-side --field-manager=agentops-handover -f -
```

Then add this and upgrade:

```yaml
autoscaling:
  enabled: true
  minReplicas: 2
  maxReplicas: 6
```

To turn autoscaling off again, set `enabled: false` and add `--force-conflicts` to that one upgrade.

## If something goes wrong

| What you see | Likely cause |
|---|---|
| `values don't meet the specifications of the schema` | The message names the setting to fix |
| Pod in `CreateContainerConfigError` | The Secret or one of its keys is missing. `kubectl describe pod` names it |
| Pod in `ImagePullBackOff` | Wrong repository, or `images.pullSecrets` is needed |
| Pod keeps restarting | `kubectl logs` shows `invalid configuration` and lists each problem |
| `agentops-migrate` fails | `kubectl -n agentops logs job/agentops-migrate` |
| Gateway has no address | The cluster has no load balancer, or no controller handles the class `eg` |

## Good to know

- **Changed a Secret?** Restart the pods: `kubectl -n agentops rollout restart deployment`. A new `postgres-password` also has to be set inside PostgreSQL, because the Secret is only read when the database is first created.
- **Stopping a worker** can take up to 75 seconds. It finishes the current step and hands the run to another worker.
- **Uninstalling** with `helm uninstall agentops -n agentops` keeps the database volumes. Deleting the volume claims erases the data for good.
- **Upgrades, rollbacks, and backups:** see [OPERATIONS.md](OPERATIONS.md).
- **Something broke later:** see [RUNBOOK.md](RUNBOOK.md).
