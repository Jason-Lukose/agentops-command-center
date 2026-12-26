# ADR 0008: Upgrades, rollbacks, and backups

Date: 2026-12-25. Status: accepted. Tasks 3.2 to 3.5, requirements K-15 to K-19.

## Decision

| Topic | Choice | Instead of |
|---|---|---|
| Schema changes | Each migration must work with the previous version. Remove a column one release after the last code that uses it | Stopping the app for every upgrade |
| Enforcing that | A unit test reads each migration and refuses risky statements. A written reason in the SQL allows one | Relying on review alone |
| Rollback | `helm rollback` for the app. The schema stays | "Down" migrations, which can delete data and are rarely tested |
| Failed migration | An operator resolves it with documented commands | Automatic repair, which would guess about half-finished changes |
| Backup | `pg_dump` of PostgreSQL only, through the database pod | Copying the volume, which ties the backup to one storage system. Backing up Redis, which could disagree with PostgreSQL |
| Restore | One transaction, then the migration job, with the app stopped | Restoring under a running app |

## Downside accepted
- Rollback is safe for one version back only.
- The migration test reads text. It cannot judge a data change or a slow query.
- Prisma does not run a migration in a transaction, so a failed one can be half applied.
- Everything since the last backup is lost. There is no point-in-time recovery for the bundled database.
- Backups are not encrypted by the script or scheduled by the chart.
