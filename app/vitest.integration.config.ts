import path from "node:path";
import { defineConfig } from "vitest/config";
import { testEnv } from "./integration/env";

// Real PostgreSQL and Redis, in throwaway containers (needs Docker).
export default defineConfig({
  test: {
    include: ["integration/**/*.itest.ts"],
    globalSetup: "./integration/globalSetup.ts",
    setupFiles: "./integration/database.ts",
    testTimeout: 40_000,
    hookTimeout: 40_000,
    env: testEnv,
  },
  resolve: { alias: { "@": path.resolve(__dirname, "./src") } },
});
