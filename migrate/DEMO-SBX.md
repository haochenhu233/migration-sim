# SBX live demo — presenter's script (not for the trainees)

Goal: in about two hours, two new operators see the whole path once, driven by you, on the real
SBX, with `TRAINING.md` open on their side. They then run the second wave themselves. The point
is not the tool, it is the habits: read the verdict line, re-run instead of improvise, know what
leaves the environment.

The trainees get the two bundle directories only -- `~/redis-scan` and `~/redis-migrate` on the bastion
(built by `make-bundle.sh` in each repo; the repos themselves are never pulled on the bastion). You type
every command from those directories so what they see is what `TRAINING.md` says. Your own helpers
(`verify/`, `scripts/reset-scaled.sh`) stay in the repo checkout `~/ocfp/migration-sim`.

SBX facts (check `~/redis-migrate/runs/sbx/README` on the bastion for the two values marked ⚠):
env `sbx-us`, run dir `~/redis-migrate/runs/sbx`, 2 orgs × 10 Redis (`scla-redis-NN`, `sclb-redis-NN`), ~120 sim
apps that self-report on `GET /check`, services pattern `'^(scla|sclb)-redis-'`,
`--wave-size 4 --max-apps 40` → 5–6 waves, director with **4 workers** → `--max-inflight 4`,
⚠ services network name and ⚠ cloud-config name for `free-ips.sh`.

## Timing (what can and cannot be live)

| block | wall time | live? |
|---|---|---|
| scan (`run` + `scan-apps` + `list-redis` + `merge`) | 5–10 min | yes, start it while you talk |
| plan, name-check | 2 min | yes |
| provision waves 1–2 (8 Valkeys, 4 at a time) | ~15–20 min | yes — the hollow/max-inflight story fills it |
| provision-check, preflight, dry-run | 3 min | yes |
| apply wave 1 (4 services, ~20 apps) | 10–15 min | yes, `status` on the second screen |
| hand rollback of one service, re-apply | 5 min | yes |
| apply wave 2 — **trainees drive** | 15 min | yes |
| provision 3–last, apply 3–last | hours | no — their homework this week |

Total ≈ 2 h 15 with questions. If you have only one hour: do the provision of waves 1–2 the
evening before (steps D1–D4 below), start the session at `provision-check`.

## The day before (30 min)

```bash
# on your laptop: build both bundles from the committed state and copy them over
bash ~/work/genesis-community/redis-to-valkey-migration/redis-consumer-discovery/make-bundle.sh
bash ~/work/genesis-community/redis-to-valkey-migration/migration-sim/scripts/make-bundle.sh
scp ~/work/genesis-community/redis-to-valkey-migration/bundles/redis-{scan,migrate}.tgz <bastion>:~/

# on the bastion
cd ~ && rm -rf redis-scan redis-migrate && tar xzf redis-scan.tgz && tar xzf redis-migrate.tgz && cat redis-migrate/VERSION redis-scan/VERSION
cd ~/ocfp/migration-sim && git pull                                     # your helpers; same commit as the migrate bundle
mkdir -p ~/redis-migrate/runs/sbx && cp ~/ocfp/migration-sim/runs/sbx/{vault.conf,bosh.conf,safe-run.sh,README} ~/redis-migrate/runs/sbx/   # vault.conf holds the relative path runs/sbx/safe-run.sh -- fine from ~/redis-migrate
cd ~/redis-migrate
cf curl /v3/info | head -3
genesis @sbx-us b env
ls runs/sbx/                                   # expect exactly: README bosh.conf safe-run.sh vault.conf -- NO waves.tsv / ledger.jsonl
bash runs/sbx/safe-run.sh "safe get secret/$(cf curl '/v3/service_instances?names=scla-redis-01' | jq -r '.resources[0].guid'):instance_name"
bash free-ips.sh --network <services net> --cloud-config <cc name> --out /tmp/free.txt; tail -3 /tmp/free.txt
cf apps -o <scla org> | grep -c started
SIM_APP_RE='^scl[ab]-app-' bash ~/ocfp/migration-sim/verify/apps-list.sh && bash ~/ocfp/migration-sim/verify/snapshot.sh baseline && tail -2 ~/ocfp/migration-sim/verify/data/*baseline.jsonl
```

- The reset ran in `~/ocfp/migration-sim/runs/sbx`; the copy under `~/redis-migrate/runs/sbx` holds only
  the four files above. `waves.tsv` must be absent (a stale plan
  would be read by `status`). If present, it is from an earlier rehearsal in this copy: move it out of the way.
- `safe get` must print `scla-redis-01`; if it prompts or fails, `genesis @sbx-us b env` again.
- `free-ips` must show ≥ 25 free addresses (20 Valkeys + headroom). Fewer → the reset's deletes
  are still running; wait, or `cf services` for leftover `-valkey-staged` instances.
- The baseline snapshot is what you show at the end: `server: redis` for every app now,
  `server: valkey` for wave 1 later.

**Seed one teaching hazard (optional, 1 min).** Pick a started app of a wave-1-sized service and
give it a redis-named variable the sim app ignores:

```bash
cf set-env <scla app of scla-redis-03> REDIS_SERVICE redis      # no restart needed for the scan
```

The scan will flag it `static-ref: env-key`, `plan --isolate hazard` will put that component in
the last wave, and you can show `env-exempt.txt` as the way to tell the scan a name is harmless.
Remove it after the demo (`cf unset-env …`) so the next rehearsal starts clean.

Open on your screen: three terminals — one for the commands, one for `status`, one with this file.
On theirs: `TRAINING.md` and `ROLLBACK-CAUSES.md`. They work from their own bastion, not yours: the
run directory and its ledger exist only on yours, so during the session they tell you what to type.

## The session

Say the four-sentence idea from `TRAINING.md` first (rebind, keep the name, ledger, grace
period). Then every step in the same rhythm: **command → what to look at → why it exists →
what "not good" looks like.** Do not explain options they will not use today.

### S1. Scan (10 min, start it, talk over it)

```bash
cd ~/redis-scan; D=~/redis-scan/scan-$(date +%F-%H%M)
bash redis-consumer-discovery.sh run        sbx-us --path $D
bash redis-consumer-discovery.sh scan-apps  sbx-us --path $D
bash redis-consumer-discovery.sh list-redis sbx-us --path $D
bash redis-consumer-discovery.sh merge      sbx-us --path $D
```

Show: the `env-exempt:` line of `scan-apps`; in `merged_report.csv` one `cf-bind` row with
`live_connection=yes`, one with `no` (a stopped app of the silent service `*-redis-10`), and the
seeded `env-key` row (`grep env-key $D/merged_report.csv | cut -d, -f1,5,6,7`). Say: the report
is the input of everything after; names inside, never leaves. Skip `scan-ups` (nothing in SBX
uses one; say what it is for).

### S2. Plan (5 min)

```bash
cd ~/redis-migrate
bash migrate.sh plan $D/merged_report.csv --run runs/sbx \
     --services '^(scla|sclb)-redis-' --wave-size 4 --max-apps 40 --isolate hazard
cat runs/sbx/plan-summary.md
column -ts $'\t' runs/sbx/waves.tsv | less -S          # q to leave
bash migrate.sh name-check --fix --run runs/sbx
```

Show: the wave table (silent first, the hazard component last), one multi-bound app and its two
services in the same wave (`awk -F'\t' '$12 ~ /multi-bound/' runs/sbx/waves.tsv | head -3`),
and that `plan-summary.md` is the only file that may be pasted out. `name-check`: expect
`in sync` for all 20 after one or two `safe` calls.

### S3. Provision waves 1–2 (20 min — the talk about hollow Valkeys goes here)

```bash
export BOSH_CMD="genesis @sbx-us b"
bash free-ips.sh --network <services net> --cloud-config <cc name> --plan runs/sbx/waves.tsv --out runs/sbx/free-ips.txt
time bash migrate.sh provision --waves 1-2 --max-inflight 4 --run runs/sbx
```

While it builds (the status terminal: `watch -n 10 "cf services -o <scla org> | grep valkey-staged"`):
tell the hollow story in three sentences — the broker's hourly cleanup deletes a create whose
BOSH task has not started; CF still says succeeded; `--max-inflight` keeps creates below the
workers so none queues. Show the gate line `--max-inflight 4: … next create waits` when it
appears. Then `provision-status` — the `staged` count must equal the services of waves 1–2.

If a create fails (SBX has done this: an address in use): say "this is the normal case", and
re-run the same `provision` — it deletes the failed leftover and creates it again. That *is* the
lesson; do not hide it.

### S4. Provision-check, preflight, dry-run (5 min)

```bash
genesis @sbx-us b env > /dev/null
bash migrate.sh provision-check --waves 1-2 --run runs/sbx
bash migrate.sh preflight --wave 1 --run runs/sbx
bash migrate.sh dry-run   --wave 1 --run runs/sbx | less      # scroll one service, one app, then q
```

Show: the verdict line of each, nothing else. Say: `apply` refuses without a fresh OK from
`provision-check` — this is the gate that caught the hollow one on 2026-10-20. In `dry-run`, point
at the rollback column: every step knows its undo before it runs.

### S5. Apply wave 1 (15 min)

The status terminal: `watch -n 5 -c "bash migrate.sh status --run runs/sbx"`.

```bash
bash runs/sbx/safe-run.sh "safe get secret/<a wave-1 redis guid>:instance_name"
time bash migrate.sh apply --wave 1 --run runs/sbx
```

Narrate the two phases as they scroll: services phase (two renames + name-sync per service),
apps phase (bind, unbind, restart, verify, one app at a time). When the first service turns
`VERIFIED` on the watch screen: `cf env <one of its apps> | grep -A3 '"valkey"'` and
`curl -sk https://<that app route>/check | jq '{server,version,endpoint,connected}'` → `server: valkey`.
That is the moment the demo is about.

### S6. A rollback, by hand, and the re-apply (5 min)

```bash
S=$(awk -F'\t' '$1==1 {print $3}' runs/sbx/waves.tsv | sort -u | head -1)    # a service of wave 1
bash migrate.sh rollback --wave 1 --service $S --reason "demo: team asked" --run runs/sbx
bash migrate.sh status --wave 1 --run runs/sbx          # ROLLED-BACK, apps back on redis
curl -sk https://<one of its app routes>/check | jq .server     # redis
bash migrate.sh apply --wave 1 --run runs/sbx           # only that service is redone
```

Say: this is what the tool does on its own when a verify fails; the Redis still has the data
because nothing was deleted. Open `ROLLBACK-CAUSES.md` and read row 1 aloud (the `REDIS_SERVICE`
env var) — it is the seeded hazard from S1.

### S7. They drive wave 2 (15 min)

They drive, you type: they read the commands off `TRAINING.md` and tell you each one, including the
options -- `provision-check --wave 2`, `preflight --wave 2`, `apply --wave 2`, `status --wave 2`,
`name-sync --wave 2`, one `cf env`, one `/check`. You type exactly what they say and only answer
questions. Watch for: a tool before `genesis … b env`, piping genesis to `head`, asking for
`status --wave 2` (names) to be pasted into chat instead of the TOTAL line.

### S8. Close (5 min)

```bash
bash migrate.sh status --run runs/sbx            # TOTAL line: what may be pasted out
bash ~/ocfp/migration-sim/verify/snapshot.sh after-wave2; jq -r '[.server] | @tsv' ~/ocfp/migration-sim/verify/data/*after-wave2.jsonl | sort | uniq -c
```

After the session, reset SBX from your bastion (`bash ~/ocfp/migration-sim/scripts/reset-scaled.sh --run runs/sbx --go`
from `~/redis-migrate`; your ledger covers waves 1-2). Homework, written on the board: on their own bastion,
with their own copies of the two bundles, the whole path alone -- `runs/sbx` from RUNBOOK §1 (vault.conf,
bosh.conf, safe-run.sh), scan, `plan` with the S2 options, `provision --waves 1-<last> --max-inflight 4`,
`provision-check`, `apply` in two lanes, `status`. At the end they put SBX back themselves, with the
commands they already know: `rollback --wave N --service <name>` for every service (TRAINING §7), then
`cf delete-service <name>-valkey-staged` for every staged Valkey. The run directory stays on their bastion. A script change during the week means a rebuilt bundle and the whole directory replaced on the
bastion, never a single file copied in. Point at the "What may be pasted out" table one last time.

## If something goes wrong during the demo

| what | do | say |
|---|---|---|
| `provision` create failed (address in use) | re-run the same `provision` | "the normal case; nothing is created twice" |
| `provision-check` HOLLOW | run the purge command it prints, `provision --wave N`, check again | "this is why the step exists" |
| `preflight` FAIL "no provision-check line" | `provision-check --wave N` | "the gate" |
| vault prompt inside a tool | Ctrl-C, `genesis @sbx-us b env`, re-run | "every terminal, every day" |
| an app rolls back by itself | `status --wave 1`, `cf logs <app> --recent`, `ROLLBACK-CAUSES.md` | "a rollback is information" |
| your terminal dies mid-`apply` | open a new one, `genesis @sbx-us b env`, re-run the same `apply` | "every command continues where it stopped" |

## Rehearsal checklist — fill this in and send it to me

Run the whole session alone once, with a timer, and note:

1. `time` of: scan, provision 1–2, apply wave 1, apply wave 2 (paste the four lines).
2. Did `free-ips` show ≥ 25 free after the reset? If not, how many, and what was still there.
3. Did any create fail? (the counts line of `provision`, the `TOTAL` line of `provision-status`.)
4. The `PROVISION-CHECK:` and `PREFLIGHT:` lines, verbatim.
5. Did the seeded `REDIS_SERVICE` app land in the last wave (`plan-summary.md` isolated-waves table)?
6. Did `status` after wave 1 show every service `VERIFIED`, and did the hand rollback + re-apply
   leave that service `VERIFIED` again? (`TOTAL` line before/after.)
7. Where did you hesitate or look something up — the step and the question. Those are the places
   `TRAINING.md` needs a sentence, and the places the trainees will stumble.
8. Anything you had to type that is not in `TRAINING.md`.

Send the numbers and the lines (no names); I will tighten both files from that.
