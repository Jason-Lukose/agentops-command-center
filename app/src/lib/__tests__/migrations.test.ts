import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";
import { describe, expect, it } from "vitest";
import { migrationProblems } from "../../../prisma/migrationRules";

const folder = path.resolve(__dirname, "../../../prisma/migrations");
const migrations = readdirSync(folder, { withFileTypes: true }).filter((entry) => entry.isDirectory());

describe("migrations work with the previous version (K-16)", () => {
  it.each(migrations.map((entry) => entry.name))("%s", (name) => {
    expect(migrationProblems(readFileSync(path.join(folder, name, "migration.sql"), "utf8"))).toEqual([]);
  });

  it.each([
    `DROP TABLE "runs"`,
    `ALTER TABLE "runs" DROP COLUMN "output"`,
    `ALTER TABLE "runs" RENAME COLUMN "output" TO "result"`,
    `ALTER TABLE "runs" ALTER COLUMN "latencyMs" SET DATA TYPE BIGINT`,
    `ALTER TABLE "runs" ALTER COLUMN "output" SET NOT NULL`,
    `ALTER TABLE "runs" ALTER COLUMN "input" DROP DEFAULT`,
    `ALTER TABLE "runs" ADD COLUMN "owner" TEXT NOT NULL`,
    `ALTER TABLE "runs" ADD COLUMN "a" TEXT NOT NULL DEFAULT '', ADD COLUMN "b" TEXT NOT NULL`,
    `ALTER TABLE "runs" ADD CONSTRAINT "short" CHECK ("latencyMs" < 1000)`,
    `ALTER TYPE "RunStatus" ADD VALUE 'paused'`,
    `CREATE UNIQUE INDEX "one" ON "runs"("workflowId")`,
    `CREATE INDEX "slow" ON "runs"("finishedAt")`,
    `DELETE FROM "runs"`,
    `-- harmless note\nDROP TABLE "runs"`,
  ])("refuses %s", (sql) => {
    expect(migrationProblems(`${sql};`)).toHaveLength(1);
  });

  it.each([
    `ALTER TABLE "runs" ADD COLUMN "note" TEXT`,
    `ALTER TABLE "runs" ADD COLUMN "tries" INTEGER NOT NULL DEFAULT 0`,
    `CREATE INDEX CONCURRENTLY "fast" ON "runs"("finishedAt")`,
    `CREATE TABLE "tags" ("id" TEXT NOT NULL); CREATE UNIQUE INDEX "t" ON "tags"("id")`,
    `-- DROP TABLE "runs"\nCREATE TABLE "tags" ("id" TEXT NOT NULL)`,
    `-- previous-version-safe: unused since 0.2\nALTER TABLE "runs" DROP COLUMN "note"`,
  ])("accepts %s", (sql) => {
    expect(migrationProblems(`${sql};`)).toEqual([]);
  });

  it("allows only the statement the reason is written on", () => {
    const sql = `-- previous-version-safe: unused\nDROP TABLE "a";\nDROP TABLE "b";`;
    expect(migrationProblems(sql)).toHaveLength(1);
  });
});
