import { checkDependencies } from "@/lib/health";

export const dynamic = "force-dynamic";

// PostgreSQL is required. Redis is not: without it, people can still read runs
// and traces, and starting or approving a run returns 503. See ADR 0003.
export async function GET() {
  const checks = await checkDependencies();
  if (checks.postgres !== "ok") return Response.json({ status: "unavailable", checks }, { status: 503 });
  return Response.json({ status: checks.redis === "ok" ? "ok" : "degraded", checks });
}
