import { execFileSync } from "node:child_process";
import { connect, createServer, type AddressInfo, type Socket } from "node:net";

const POSTGRES_PORT = 55433;
const REDIS_PORT = 56379;

export const testEnv = {
  DATABASE_URL: `postgresql://test:test@127.0.0.1:${POSTGRES_PORT}/test`,
  REDIS_URL: `redis://127.0.0.1:${REDIS_PORT}/0`,
  PROVIDER_MODE: "mock",
};

export function compose(...args: string[]): string {
  return execFileSync("docker", ["compose", "-f", "integration/compose.yml", ...args], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  });
}

/** Test files run at the same time, so each one gets its own Redis database. */
export function selectRedisDb(index: number): string {
  process.env.REDIS_URL = `redis://127.0.0.1:${REDIS_PORT}/${index}`;
  return process.env.REDIS_URL;
}

export interface OutageProxy {
  url: string;
  down: () => Promise<void>;
  up: () => Promise<void>;
}

/**
 * A pass-through to a database that one test can cut without affecting others.
 * down() drops open connections and refuses new ones, like a stopped server.
 */
export async function outageProxy(target: string): Promise<OutageProxy> {
  const url = new URL(target);
  const targetPort = Number(url.port);
  const sockets = new Set<Socket>();
  const server = createServer((client) => {
    const upstream = connect(targetPort, "127.0.0.1");
    for (const socket of [client, upstream]) {
      sockets.add(socket);
      socket.on("error", () => {});
      socket.on("close", () => {
        sockets.delete(socket);
        client.destroy();
        upstream.destroy();
      });
    }
    client.pipe(upstream).pipe(client);
  });
  const listen = (port: number) =>
    new Promise<void>((resolve, reject) => server.once("error", reject).listen(port, "127.0.0.1", resolve));

  await listen(0);
  const { port } = server.address() as AddressInfo;
  url.port = String(port);
  return {
    url: url.toString(),
    up: () => listen(port),
    down: () =>
      new Promise((resolve) => {
        server.close(() => resolve());
        for (const socket of sockets) socket.destroy();
      }),
  };
}
