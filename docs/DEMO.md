# Demo script (3 to 5 minutes)

Prepare: `deploy/kind-up.sh`, then `deploy/monitoring-up.sh`. Open the site, Grafana, and one terminal in large type. Do not show `deploy/.local`, which holds passwords.

| Time | Show | Say |
|---|---|---|
| 0:00 | The app's dashboard | "A hospital wants this AI tool, but its data cannot leave the building. So they must run it themselves, and I won't be there when it breaks." |
| 0:25 | Start a run, approve it, see it finish | "It runs AI steps, waits for a person, and records everything." |
| 0:55 | `helm history agentops -n agentops`, then `deploy/check-upgrade.sh` | "I'm upgrading it, including the database, while work is running." Read out the lost-runs line. |
| 1:50 | `deploy/check-rollback.sh` | "Now a broken release. The old version keeps serving, and one command goes back." |
| 2:30 | `deploy/exercise.sh start`, then Grafana and the firing alert | "A script broke something, and I don't know what. The alert links to the runbook." |
| 3:20 | Fix it from `docs/RUNBOOK.md` | Say what you see, what it rules out, and what you do. |
| 4:00 | `docs/CASE_STUDY.md` | "The most useful lesson: a backup copy that reported success was cut short. So nothing counts until it has been restored." |
| 4:30 | End on the limitations | "It is tested on one node with a mock AI provider. Next is a stranger installing it from the guide." |

Speed up the waiting parts when you edit. Record the upgrade, rollback, and `deploy/check-restore.sh` separately as well; the project's definition of done asks for all three on video.
