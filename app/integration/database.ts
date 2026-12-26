import { randomUUID } from "node:crypto";
import { Client } from "pg";
import { testEnv } from "./env";

// Runs before each test file. Every file gets its own PostgreSQL database, copied
// from the migrated one. A worker's recovery sweep looks for unfinished runs with
// no job in its Redis database, so in a shared PostgreSQL it would pick up the
// runs of other test files, whose jobs are in other Redis databases.
const url = new URL(testEnv.DATABASE_URL);
const template = url.pathname.slice(1);
const name = `${template}_${randomUUID().replaceAll("-", "")}`;

url.pathname = "/postgres";
const admin = new Client({ connectionString: url.toString() });
await admin.connect();
await admin.query(`CREATE DATABASE ${name} TEMPLATE ${template}`);
await admin.end();

url.pathname = `/${name}`;
// Set before the test file imports lib/db, which reads it once.
process.env.DATABASE_URL = url.toString();
