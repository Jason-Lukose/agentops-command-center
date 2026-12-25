export const dynamic = "force-dynamic";

// Only proves the process can answer. If this checked a database, a database
// outage would make Kubernetes restart every healthy pod.
export function GET() {
  return Response.json({ status: "ok" });
}
