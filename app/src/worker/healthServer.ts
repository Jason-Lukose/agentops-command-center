import { createServer } from "node:http";
import { collectDefaultMetrics } from "prom-client";
import { checkDependencies } from "../lib/health";
import { log } from "../lib/logger";
import { workerRegistry } from "../lib/metrics";
import { serveMetrics } from "../lib/metricsServer";

/** Health and metrics endpoints for a process that has no web server of its own. */
export function startHealthServer(port: number) {
  collectDefaultMetrics({ register: workerRegistry });
  const server = createServer(async (req, res) => {
    const reply = (code: number, body: object) => {
      res.writeHead(code, { "content-type": "application/json" });
      res.end(JSON.stringify(body));
    };
    if (req.url === "/health/live") return reply(200, { status: "ok" });
    if (req.url === "/health/ready") {
      // Unlike the web process, the worker can do nothing without either one.
      const checks = await checkDependencies();
      const ready = checks.postgres === "ok" && checks.redis === "ok";
      return reply(ready ? 200 : 503, { status: ready ? "ok" : "unavailable", checks });
    }
    if (req.method === "GET" && req.url === "/metrics") {
      return serveMetrics(res, () => workerRegistry.metrics());
    }
    reply(404, { status: "not found" });
  });
  server.on("error", (err) => {
    log.error("health server failed; is WORKER_HEALTH_PORT already in use?", { err });
    process.exit(1);
  });
  server.listen(port);
}
