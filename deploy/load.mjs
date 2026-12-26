// Keeps the demo workflow busy while something happens to the cluster, then
// says what became of every run. Used by check-upgrade.sh and check-rollback.sh.
//
// It starts runs, approves them when they pause, and polls readiness. SIGTERM
// (or the stop file) stops new runs; it then waits for the accepted ones.
// JSON goes to stdout and a summary to stderr. Exit 1 means a run was lost or
// failed for a reason the mock provider does not explain, or a health check failed.
import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import http from "node:https";
import { parseArgs } from "node:util";

const { values: opt } = parseArgs({
  options: {
    url: { type: "string", default: "https://agentops.localhost:8443" },
    "curl-config": { type: "string", default: `${import.meta.dirname}/.local/curl.conf` },
    rate: { type: "string", default: "2" }, // new runs per second, at most
    "max-active": { type: "string", default: "20" }, // and never more unfinished than this
    "drain-seconds": { type: "string", default: "90" },
    "health-ms": { type: "string", default: "250" },
    "stop-file": { type: "string" },
    "window-file": { type: "string" }, // while it exists, the upgrade is happening
    "status-file": { type: "string" }, // live counts, for the calling script
    "ids-file": { type: "string" },
  },
});

// The same login and CA that curl uses, so no password is ever an argument.
const config = readFileSync(opt["curl-config"], "utf8");
const setting = (name) => config.match(new RegExp(`^${name} = "(.*)"$`, "m"))?.[1];
const auth = setting("user");
const ca = readFileSync(setting("cacert"));

/** One request on a new connection, so a pod that left cannot hide behind a reused one. */
function request(method, path, body, timeoutMs = 10_000) {
  return new Promise((resolve, reject) => {
    const req = http.request(new URL(path, opt.url), {
      method,
      auth,
      ca,
      agent: false,
      signal: AbortSignal.timeout(timeoutMs),
      headers: body ? { "content-type": "application/json" } : {},
      // The demo name points at this computer. TLS still checks the name.
      lookup: (_host, o, done) =>
        o.all ? done(null, [{ address: "127.0.0.1", family: 4 }]) : done(null, "127.0.0.1", 4),
    });
    req.on("error", reject);
    req.on("response", (res) => {
      let text = "";
      const finish = () => {
        let json;
        try {
          json = JSON.parse(text);
        } catch {
          // The status still counts, even if the body was cut off.
        }
        resolve({ status: res.statusCode, json });
      };
      res.setEncoding("utf8");
      res.on("data", (chunk) => (text += chunk));
      res.on("end", finish);
      res.on("error", finish);
    });
    req.end(body && JSON.stringify(body));
  });
}

const runs = new Map(); // id -> what we know about one accepted run
const starts = { rejected: 0, errored: 0, acceptedWithoutId: 0, samples: [] };
const approvals = { accepted: 0, networkErrors: 0, rejected: 0, alreadyDone: 0, retried: 0, samples: [] };
const health = { total: 0, failed: 0, degraded: 0, longestGapMs: 0, failures: [] };
let statusErrors = 0;
let pendingStarts = 0;
let stopping = false;
let window_ = null;

const sample = (list, text) => list.length < 10 && list.push(`${new Date().toISOString()} ${text}`);
const unfinished = () => [...runs].filter(([, r]) => !r.final);
const final = new Set(["succeeded", "failed", "canceled"]);

const found = await request("GET", "/api/workflows").catch((err) => ({ status: err.message }));
const workflow = found.json?.workflows?.find((w) => w.name.includes("Triage"))?.id;
if (!workflow) {
  console.error(`FAIL: cannot find the demo workflow (${found.status})`);
  process.exit(2);
}
const input = { ticket: { subject: "Refund", body: "I was charged twice", customerId: "cust_1042" } };

async function start() {
  pendingStarts++;
  try {
    const res = await request("POST", "/api/runs", { workflowId: workflow, input });
    const id = res.json?.run?.id;
    if (res.status === 202 && id) {
      // Recorded first: from here on, not finishing this run is a loss.
      runs.set(id, { acceptedAt: Date.now(), status: "queued" });
      if (opt["ids-file"]) appendFileSync(opt["ids-file"], `${id}\n`);
    } else if (res.status === 202) {
      starts.acceptedWithoutId++;
    } else {
      starts.rejected++;
      sample(starts.samples, `HTTP ${res.status} ${res.json?.error?.message ?? ""}`);
    }
  } catch (err) {
    starts.errored++;
    sample(starts.samples, err.message);
  } finally {
    pendingStarts--;
  }
}

async function read(id, run) {
  const res = await request("GET", `/api/runs/${id}`);
  const found = res.status === 200 && res.json?.run;
  if (!found) throw new Error(`HTTP ${res.status}`);
  run.status = found.status;
  if (final.has(found.status) && !run.final) {
    run.final = found.status;
    run.finishedAt = Date.now();
    run.error = found.errorMessage ?? undefined;
  }
}

async function approve(id, run) {
  if (run.approveTried) approvals.retried++;
  run.approveTried = true;
  try {
    const res = await request("POST", `/api/runs/${id}/approve`, {});
    if (res.status === 200) approvals.accepted++;
    // An earlier approval whose answer was lost has taken effect.
    else if (res.status === 409) approvals.alreadyDone++;
    else {
      approvals.rejected++;
      sample(approvals.samples, `HTTP ${res.status} ${res.json?.error?.message ?? ""}`);
    }
  } catch (err) {
    approvals.networkErrors++; // The next poll tries again if it is still waiting.
    sample(approvals.samples, err.message);
  }
}

async function follow(id, run) {
  if (run.busy) return;
  run.busy = true;
  try {
    await read(id, run);
    if (run.status === "awaiting_approval") await approve(id, run);
  } catch {
    statusErrors++;
  } finally {
    run.busy = false;
  }
}

let lastOk = Date.now();
async function poll() {
  let problem;
  try {
    const res = await request("GET", "/api/health/ready", undefined, 5_000);
    if (res.status !== 200) problem = `HTTP ${res.status}`;
    else if (res.json?.status === "degraded") health.degraded++;
    else if (res.json?.status !== "ok") problem = "unreadable answer";
  } catch (err) {
    problem = err.message;
  }
  health.total++;
  if (problem) {
    health.failed++;
    sample(health.failures, problem);
  } else {
    health.longestGapMs = Math.max(health.longestGapMs, Date.now() - lastOk);
    lastOk = Date.now();
  }
}

// What was in progress when the upgrade began, asked fresh so it is not stale.
async function watchWindow() {
  const open = opt["window-file"] && existsSync(opt["window-file"]);
  if (open && !window_) {
    window_ = { openedAt: Date.now(), activeAtStart: null };
    const active = unfinished();
    await Promise.all(active.map(([id, run]) => read(id, run).catch(() => {})));
    window_.activeAtStart = {};
    for (const [, run] of active) {
      if (!run.final) window_.activeAtStart[run.status] = (window_.activeAtStart[run.status] ?? 0) + 1;
    }
  } else if (!open && window_ && !window_.closedAt) {
    window_.closedAt = Date.now();
  }
}

const healthTimer = setInterval(poll, Number(opt["health-ms"]));
const startTimer = setInterval(() => {
  stopping ||= Boolean(opt["stop-file"] && existsSync(opt["stop-file"]));
  if (!stopping && unfinished().length + pendingStarts < Number(opt["max-active"])) start();
}, 1000 / Number(opt.rate));
process.on("SIGTERM", () => (stopping = true));
process.on("SIGINT", () => (stopping = true));

let deadline;
while (true) {
  await new Promise((done) => setTimeout(done, 500));
  await watchWindow();
  for (const [id, run] of unfinished()) follow(id, run);
  if (opt["status-file"]) {
    const succeeded = [...runs.values()].filter((r) => r.final === "succeeded").length;
    writeFileSync(
      opt["status-file"],
      JSON.stringify({ accepted: runs.size, unfinished: unfinished().length, succeeded, healthFailed: health.failed }),
    );
  }
  if (!stopping) continue;
  deadline ??= Date.now() + Number(opt["drain-seconds"]) * 1000;
  if (pendingStarts === 0 && (unfinished().length === 0 || Date.now() > deadline)) break;
}
clearInterval(startTimer);
clearInterval(healthTimer);
// One last look before anything is called lost.
await Promise.all(unfinished().map(([id, run]) => read(id, run).catch(() => {})));
health.longestGapMs = Math.max(health.longestGapMs, Date.now() - lastOk);

const all = [...runs].map(([id, r]) => ({ id, ...r }));
const failed = all.filter((r) => r.final === "failed").map((r) => ({ id: r.id, error: r.error }));
const report = {
  accepted: all.length,
  succeeded: all.filter((r) => r.final === "succeeded").length,
  failed,
  // The mock provider fails about 0.2% of runs on purpose. Anything else is a fault.
  unexpectedFailed: failed.filter((r) => !r.error?.startsWith("Mock provider transient failure")).length,
  canceled: all.filter((r) => r.final === "canceled").length,
  lost: all.filter((r) => !r.final).map((r) => ({ id: r.id, lastStatus: r.status })),
  starts,
  approvals,
  statusErrors,
  health,
  window: window_ && {
    ...window_,
    acceptedDuring: all.filter((r) => r.acceptedAt >= window_.openedAt && r.acceptedAt <= (window_.closedAt ?? Infinity)).length,
    finishedDuring: all.filter((r) => r.finishedAt >= window_.openedAt && r.finishedAt <= (window_.closedAt ?? Infinity)).length,
  },
};
console.log(JSON.stringify(report, null, 2));
console.error(
  `load: ${report.accepted} accepted, ${report.succeeded} succeeded, ${failed.length} failed, ${report.lost.length} lost; ` +
    `starts ${starts.rejected} rejected, ${starts.errored} errored; approvals ${approvals.retried} retried, ${approvals.rejected} rejected; ` +
    `health ${health.failed}/${health.total} failed, longest gap ${health.longestGapMs} ms`,
);
for (const r of failed) console.error(`load: failed ${r.id}: ${r.error}`);
for (const r of report.lost) console.error(`load: LOST ${r.id}, last seen ${r.lastStatus}`);
for (const line of health.failures) console.error(`load: health failed ${line}`);
const bad =
  report.lost.length || report.unexpectedFailed || health.failed || starts.acceptedWithoutId || !report.accepted || !health.total;
process.exit(bad ? 1 : 0);
