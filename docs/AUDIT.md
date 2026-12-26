# Repo audit before the Kubernetes work

Date: 2026-12-25. Commit audited: `affe47d`. Nothing was changed before this was recorded.

"Verified" means a command was run. "Read" means it comes from reading the code and still needs a test.

| Claim in requirements | Finding |
|---|---|
| 135 passing Vitest tests | Verified: 135/135 in 20 files. Type check and lint are clean |
| 13 REST endpoints | Verified: 13 handlers in 8 route files |
| 6 tables | **5** Prisma models. It is 6 only if Prisma's own `_prisma_migrations` table is counted |
| Playwright suite | One spec, the demo path. Not run in this audit: it needs the live stack |
| Docker | Compose runs only PostgreSQL and Redis. There is no Dockerfile and no CI |

- **Web start:** `next build`, then `next start`.
- **Worker start:** `tsx src/worker/index.ts`. `tsx` is a dev dependency, so a production-only install cannot start the worker.
- **Migrations:** run by hand with `prisma migrate dev`. One migration exists. The `prisma` CLI is also a dev dependency.
- **Environment variables:** `DATABASE_URL`, `REDIS_URL`, `PROVIDER_MODE`, `LLM_BASE_URL`, `LLM_API_KEY`, `LLM_MODEL`, `NODE_ENV`.
- **Health checks:** none in the app. Only the Compose databases have them.

## Problems found

| # | Problem | Basis | Handled in |
|---|---|---|---|
| F1 | `app/.env.example` was never committed, because `app/.gitignore` ignores `.env*`. The README quick start fails on a clean clone | Verified | 1.1 |
| F9 | A fresh install has no Prisma client, because Prisma 7 no longer generates it during `migrate dev`. Seeding fails. Found by the clean-clone test in 1.1 | Verified | 1.1 |
| F2 | Production dependencies: 2 critical, 11 high, 8 moderate advisories. Next.js 16.2.10 is affected by several RCE and SSRF advisories | Verified (`npm audit`) | 1.2 |
| F3 | A missing `REDIS_URL` silently becomes `localhost:6379`. `DATABASE_URL` is not checked | Read | 1.4 |
| F4 | In production, `getRunsQueue()` creates a new queue connection on every enqueue, because it caches only outside production | Read | 1.5 |
| F5 | If Redis is down, enqueue is configured to retry forever, so the request may hang instead of failing | Read | 1.5 |
| F6 | Worker shutdown waits for the whole run, with no upper bound | Read | 1.8 |
| F7 | LLM calls have a 30s timeout but no token limit. Workflows have no maximum step count (G-15) | Read | 1.7 |
| F8 | A run can be saved to PostgreSQL but never queued if the process dies between the two writes. A job that stalls twice is failed by BullMQ without updating the run row | Read | Milestone 3, needed for K-17 |

## Baseline to protect

`npm test`: 20 files, 135 tests, all passing. `npx tsc --noEmit` and `npm run lint`: clean.
