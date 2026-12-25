import { execFileSync } from "node:child_process";
import { compose, testEnv } from "./env";

export default function setup() {
  compose("up", "-d", "--wait");
  execFileSync("npx", ["prisma", "migrate", "deploy"], {
    env: { ...process.env, ...testEnv },
    stdio: "pipe",
  });
  return () => void compose("down", "-v");
}
