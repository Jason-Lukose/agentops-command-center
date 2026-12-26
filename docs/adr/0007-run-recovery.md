# ADR 0007: Workers queue lost runs again

Date: 2026-12-25. Status: accepted. Task 3.1, requirement K-17, audit finding F8.

## Context
A run lives in two places: its row in PostgreSQL and its job in Redis. They cannot be written in one transaction, so a run can lose its job:

- The web process dies between saving the run and queueing it.
- A job stalls twice, and BullMQ fails it without touching the run.
- Redis starts empty after a restore, because only PostgreSQL is backed up.

## Options
1. An outbox table: save "to be queued" with the run, and have a process publish it.
2. A regular check that compares the two and queues what is missing.
3. Leave it, and let an operator restart stuck runs.

## Decision
Option 2. Every 15 seconds one worker lists the unfinished runs in PostgreSQL and the live jobs in Redis, and queues the runs that have no job (`app/src/lib/recovery.ts`).

- **Two looks.** A run is queued again only if it has no job on two looks in a row. A healthy run has none for a moment, between the two writes.
- **One worker at a time,** through a Redis lock that expires by itself, so a dead holder blocks nobody for long.
- **At most 3 recoveries in 24 hours.** Then the run is failed with a message. Otherwise a step that crashes its worker would crash every worker, forever.

Option 1 covers only the first cause. It also needs a new table and a publisher.

## Evidence
`integration/recovery.itest.ts` and `recovery.test.ts`.

## Downside accepted
A lost run waits 15 to 30 seconds. If the web process pauses for longer than that between the two writes, the run can get two jobs and its steps can run twice. That fits the at-least-once rule in ADR 0002. A step that crashes its worker can run up to 8 times before the run is failed.
