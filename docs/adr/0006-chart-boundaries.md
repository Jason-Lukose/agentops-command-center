# ADR 0006: What the chart installs, and what it only refers to

Date: 2026-12-25. Status: accepted. Tasks 2.2 to 2.4, requirements K-07, K-10, K-12, K-13.

## Decision

| Topic | The chart | The operator |
|---|---|---|
| Secrets | Refers to one Secret by name. Never creates one | Creates it, by hand or with their secret manager |
| Gateway | Creates a Gateway and its routes | Installs the controller, which is cluster-wide software |
| Certificate | Refers to an existing TLS Secret | Issues and renews it |
| Databases | Optional demo databases from official images | Runs the production ones |

- **Password login** uses Envoy Gateway's `SecurityPolicy`, because Gateway API has no standard for it. Other controllers work with `basicAuth` off.
- **Network policies** cover only the bundled databases. The chart cannot know which addresses a live LLM provider or an external database uses, so app pods are not restricted.
- **Pods** meet the "restricted" Pod Security level, Kubernetes' strictest built-in one.
- **No CPU limits.** They slow a pod down even when the node is idle. Memory limits are set, because memory cannot be shared that way.
- **Disruption budgets** use `maxUnavailable: 1`. With one replica, `minAvailable: 1` would block node maintenance forever.

## Downside accepted
Installing takes more than one command, since the controller and Secrets come first. The bundled databases have no failover or backups. Changing a Secret does not restart the pods.
