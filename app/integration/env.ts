import { execFileSync } from "node:child_process";

export const testEnv = {
  DATABASE_URL: "postgresql://test:test@127.0.0.1:55433/test",
  REDIS_URL: "redis://127.0.0.1:56379",
  PROVIDER_MODE: "mock",
};

export function compose(...args: string[]): string {
  return execFileSync("docker", ["compose", "-f", "integration/compose.yml", ...args], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  });
}
