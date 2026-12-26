#!/usr/bin/env bash
# Fault: a release whose new web and worker pods cannot start. The old pods keep
# serving. VARIANT=image (default): a tag that does not exist. VARIANT=secret:
# live LLM mode although the Secret has no llm-api-key.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=faults/lib.sh
source faults/lib.sh

inject() {
  local change
  case ${VARIANT:-image} in
    image) change="images.web.tag=0.0.0-missing,images.worker.tag=0.0.0-missing" ;;
    secret)
      [ -z "$(k get secret agentops-secrets -o jsonpath='{.data.llm-api-key}')" ] ||
        fail "the Secret already has llm-api-key, so nothing would be missing"
      change="provider.mode=live,provider.baseUrl=http://llm.invalid/v1,provider.model=test-model"
      ;;
    *) fail "unknown VARIANT" ;;
  esac
  track_runs 3
  if h upgrade agentops chart --reset-then-reuse-values --set "$change" --wait --timeout 60s >/dev/null 2>&1; then
    fail "helm reported success, so the pods started"
  fi
  # A slow migration job would also make helm give up, before any new pod.
  k get pods -l 'app.kubernetes.io/component in (web,worker)' -o json |
    jq -e 'any(.items[].status.containerStatuses[]?; .state.waiting != null)' >/dev/null ||
    fail "no new pod is stuck, so nothing was injected"
}
fix() { rollback_release; }
recovered() {
  workloads_ready
  site_ready
  tracked_runs_finish
  new_workflow_succeeds
}
fault_main "$@"
