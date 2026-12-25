# ADR 0001: Upgrade within major versions only

Date: 2026-12-25. Status: accepted. Task 1.2.

## Context
`npm audit --omit=dev` reported 2 critical, 11 high, and 8 moderate findings. Next.js 16.2.10 had several remote code execution advisories. Prisma 8 and BullMQ 6 are also out, with breaking changes.

## Options
1. Upgrade everything to the newest major version.
2. Upgrade within current major versions, and override vulnerable indirect packages.
3. Upgrade Next.js only.

## Decision
Option 2: Next.js 16.5.3, Prisma 7.10.1, BullMQ 5.81.6, and overrides for `effect`, `mysql2`, and `semver`, each within its major version.

## Result
No critical or high findings remain. Two moderate entries remain for one issue: BullMQ 5 uses a `cron-parser` version that can run out of memory on a hostile schedule (GHSA-r9w7-75q6-r884). **Not affected:** the app never creates repeating jobs, so no schedule is ever parsed.

## Downside accepted
Overrides are ours to maintain, and should be removed once Prisma and BullMQ ship fixed versions. Prisma 8 and BullMQ 6 remain future work.
