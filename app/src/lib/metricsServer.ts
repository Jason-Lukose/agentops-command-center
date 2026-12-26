import { createServer, type ServerResponse } from "node:http";
import { collectDefaultMetrics, Gauge, Registry } from "prom-client";
import { checkPostgres } from "./health";
import { log } from "./logger";
import { queueSnapshot } from "./queue";

// The web process's metrics, on their own port so that the public one never
// serves them.

const DEFAULT_PORT = 9464;

const processRegistry = new Registry();

function gauge(registry: Registry, name: string, help: string, value: number) {
  new Gauge({ name, help, registers: [registry] }).set(value);
}

/** The current dependency and queue state, in Prometheus text format. */
export async function webMetrics(): Promise<string> {
  const [postgres, queue] = await Promise.all([
    checkPostgres(),
    queueSnapshot().catch(() => undefined), // Redis is down.
  ]);

  // A new registry on every scrape: a value that cannot be read is left out,
  // instead of showing as 0 or as its last reading.
  const registry = new Registry();
  const up = new Gauge({
    name: "agentops_dependency_up",
    help: "1 if the dependency answers",
    labelNames: ["dependency"] as const,
    registers: [registry],
  });
  up.set({ dependency: "postgres" }, postgres === "ok" ? 1 : 0);
  up.set({ dependency: "redis" }, queue ? 1 : 0);

  if (queue) {
    const { counts } = queue;
    const jobs = new Gauge({
      name: "agentops_queue_jobs",
      help: "Jobs in the run queue, by state",
      labelNames: ["state"] as const,
      registers: [registry],
    });
    for (const [state, count] of Object.entries(counts)) jobs.set({ state }, count);
    gauge(
      registry,
      "agentops_queue_unfinished_jobs",
      "Jobs that are waiting, active, delayed, or paused",
      counts.waiting + counts.active + counts.delayed + counts.paused,
    );
    gauge(registry, "agentops_redis_memory_used_bytes", "Memory Redis is using", queue.memoryUsedBytes);
    // Redis reports 0 for "no limit". Left out, so used / max cannot divide by it.
    if (queue.memoryMaxBytes > 0) {
      gauge(registry, "agentops_redis_memory_max_bytes", "Redis memory limit", queue.memoryMaxBytes);
    }
  }

  return (await processRegistry.metrics()) + "\n" + (await registry.metrics());
}

/** Answers GET /metrics. A failed scrape is logged and returns 500. */
export async function serveMetrics(res: ServerResponse, read: () => Promise<string>) {
  try {
    const body = await read();
    res.writeHead(200, { "content-type": Registry.PROMETHEUS_CONTENT_TYPE });
    res.end(body);
  } catch (err) {
    log.error("metrics scrape failed", { err });
    res.writeHead(500).end();
  }
}

export function startMetricsServer(port = Number(process.env.METRICS_PORT || DEFAULT_PORT)) {
  collectDefaultMetrics({ register: processRegistry });
  const server = createServer((req, res) => {
    if (req.method === "GET" && req.url === "/metrics") return void serveMetrics(res, webMetrics);
    res.writeHead(404).end();
  });
  // The app works without metrics, so this must not stop it.
  server.on("error", (err) => log.error("metrics server failed; is METRICS_PORT already in use?", { err }));
  server.listen(port);
  server.unref(); // Never keeps a stopping web server alive.
  return server;
}
