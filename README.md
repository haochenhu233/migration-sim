# migration-sim

Rehearsal of the Redis→Valkey migration in the client SBX: test apps that genuinely use Redis and self-report via `/check`, a realistic ~100-connection population, the migration script, and the verifier/report.

**Start at [PLAN.md](PLAN.md)** — the living checklist (phases 0–4, app matrix, decisions, open questions, log).
**To run a migration:** [migrate/RUNBOOK.md](migrate/RUNBOOK.md) — scan → plan → provision → provision-check → preflight → apply, with what to do on each FAIL and what may be pasted out.
**To hand the tool to the client:** `bash scripts/make-bundle.sh` builds `./bundles/redis-migrate/` under the current directory (+ `.tgz`; `--out <dir>` elsewhere): `migrate.sh`, `free-ips.sh`, `example/safe-run.sh`, `TRAINING.md`, `RUNBOOK.md`, `ROLLBACK-CAUSES.md`, `VERSION`. The client never pulls this repo; the three documents speak of `~/redis-migrate` and `~/redis-scan` (the scan bundle, built by `make-bundle.sh` in redis-consumer-discovery) and of no foundation in particular.

Layout (fills in as phases complete): `apps/sim-go` (primary: static binaries, works air-gapped; `apps/sim-py` = reference) · `apps/sim-spring` · `apps/sim-win` · `verify/` · `migrate/` · `scenarios/` · `report/`
