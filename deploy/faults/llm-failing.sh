#!/usr/bin/env bash
# Fault: the LLM provider answers with errors. A small fake server in the cluster
# plays the provider, and the release is switched to live mode to call it. No
# real provider or key is involved. VARIANT=503 (default) is an outage, retried
# by the app. VARIANT=401 is a rejected key, which is not retried.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=faults/lib.sh
source faults/lib.sh

fake_provider() { # status code. Uses the web image, which has Node.js.
  local image
  image=$(k get deployment agentops-web -o jsonpath='{.spec.template.spec.containers[0].image}')
  k apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: { name: llm-proxy }
spec:
  selector: { matchLabels: { app: llm-proxy } }
  template:
    metadata: { labels: { app: llm-proxy } }
    spec:
      automountServiceAccountToken: false
      securityContext: { runAsNonRoot: true, runAsUser: 1000, seccompProfile: { type: RuntimeDefault } }
      terminationGracePeriodSeconds: 1
      containers:
        - name: llm-proxy
          image: $image
          command: [node, -e, "require('http').createServer((q, s) => { s.writeHead($1); s.end(); }).listen(8080)"]
          ports: [{ containerPort: 8080 }]
          readinessProbe: { tcpSocket: { port: 8080 } }
          resources: { requests: { cpu: 10m, memory: 32Mi }, limits: { memory: 96Mi } }
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
---
apiVersion: v1
kind: Service
metadata: { name: llm-proxy }
spec:
  selector: { app: llm-proxy }
  ports: [{ port: 8080 }]
YAML
  k rollout status deployment/llm-proxy --timeout=120s >/dev/null
}

inject() {
  case ${VARIANT:-503} in 503 | 401) ;; *) fail "unknown VARIANT" ;; esac
  [ -z "$(k get secret agentops-secrets -o jsonpath='{.data.llm-api-key}')" ] ||
    fail "the Secret already has llm-api-key. It must not be sent to the fake server"
  fake_provider "${VARIANT:-503}"
  remember added-key 1
  printf '{"stringData":{"llm-api-key":"fake-%s"}}' "$(openssl rand -hex 8)" |
    k patch secret agentops-secrets --type=merge --patch-file=/dev/stdin >/dev/null
  h upgrade agentops chart --reset-then-reuse-values \
    --set provider.mode=live,provider.baseUrl=http://llm-proxy:8080/v1,provider.model=test-model \
    --wait --timeout 5m >/dev/null
  track_runs 3
}
fix() {
  rollback_release
  k delete deployment,service llm-proxy --ignore-not-found >/dev/null
  [ -z "$(recall added-key)" ] ||
    k patch secret agentops-secrets --type=merge -p '{"data":{"llm-api-key":null}}' >/dev/null
}
recovered() {
  workloads_ready
  site_ready
  # Runs that used up their attempts stay failed.
  FAILED_OK=1 tracked_runs_finish
  new_workflow_succeeds
}
fault_main "$@"
