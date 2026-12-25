import path from "node:path";
import { defineConfig } from "vitest/config";
import { testEnv } from "./integration/env";

// Real PostgreSQL and Redis, in throwaway containers (needs Docker). Files run
// one at a time because some tests stop a shared container.
export default defineConfig({
  test: {
    include: ["integration/**/*.itest.ts"],
    globalSetup: "./integration/globalSetup.ts",
    fileParallelism: false,
    testTimeout: 40_000,
    hookTimeout: 40_000,
    env: testEnv,
  },
  resolve: { alias: { "@": path.resolve(__dirname, "./src") } },
});
