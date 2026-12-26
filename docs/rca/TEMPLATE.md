# RCA: short title of what broke

Blameless: describe what the system allowed and what people knew at the time, not who was at fault. Copy this file to `YYYY-MM-DD-short-title.md`. Use synthetic data only, and no secrets.

- **Date:**
- **Author:**
- **Status:** draft / reviewed
- **Environment and commit:**

## Summary

Two or three sentences: what happened, for how long, and how it ended.

## Impact

- **Users saw:**
- **Duration:** from first effect to confirmed recovery
- **Runs:** accepted / delayed / failed / lost
- **Data:**

## Timeline

Times in UTC, from logs, alerts, and `helm history`. Write "not known" rather than guessing.

| Time | Event | Source |
|---|---|---|
| | Fault began | |
| | First user-visible effect | |
| | Alert fired | |
| | Responder started | |
| | Cause identified | |
| | Fix applied | |
| | Recovery confirmed | |
| | Alert cleared | |

**Time to detect:**  **Time to diagnose:**  **Time to recover:**

## Cause

What broke and why, with the evidence (commands and their output).

## Contributing factors

What made it more likely, harder to find, or slower to fix.

## Fix

What was done to restore service. Say whether the runbook's steps worked as written.

## Prevention

| Action | Type (prevent / detect / respond) | Owner | Status |
|---|---|---|---|
| | | | open |

## What went well

## What was unclear or slow

Include anything wrong or missing in [RUNBOOK.md](../RUNBOOK.md).
