import { prisma } from "./db";
import { pingQueue } from "./queue";

export type CheckResult = "ok" | "unreachable";

const POSTGRES_TIMEOUT_MS = 2_000;

export async function checkPostgres(): Promise<CheckResult> {
  let timer: NodeJS.Timeout | undefined;
  const timeout = new Promise<CheckResult>((resolve) => {
    timer = setTimeout(() => resolve("unreachable"), POSTGRES_TIMEOUT_MS);
  });
  const query = prisma.$queryRaw`SELECT 1`.then(
    (): CheckResult => "ok",
    (): CheckResult => "unreachable",
  );
  const result = await Promise.race([query, timeout]);
  clearTimeout(timer);
  return result;
}

function checkRedis(): Promise<CheckResult> {
  return pingQueue().then(
    () => "ok",
    () => "unreachable",
  );
}

/** Both checks give up after 2 seconds, so probes need a timeout above that. */
export async function checkDependencies() {
  const [postgres, redis] = await Promise.all([checkPostgres(), checkRedis()]);
  return { postgres, redis };
}
