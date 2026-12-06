# Redis → Valkey migration — the operator's path, step by step

This is the runbook for someone taking over the migration. It says what each step does, why
it exists, what a good result looks like, and what to do when it does not. It does not explain
the code; `RUNBOOK.md` has every option.

Everything runs on the foundation's bastion, from two directories you were given:
`~/redis-migrate` (the migration tool: `migrate.sh`, `free-ips.sh`, this file, `RUNBOOK.md`,
`ROLLBACK-CAUSES.md`) and `~/redis-scan` (the scan: `redis-consumer-discovery.sh` and its helpers,
`USAGE.md`). If they live somewhere else, read the paths accordingly. `<env>` is the genesis
environment name; the run directory is `runs/<env>` inside `~/redis-migrate`. `VERSION` in each
directory says which build it is; a newer build replaces the whole directory (never a single file).

## The idea in four sentences

1. A Redis service instance cannot be changed into a Valkey; the app has to be **rebound**: a new
   Valkey is created next to the Redis, the app is bound to it, unbound from the Redis, restarted.
2. The app keeps its service **name**, so nothing in the app changes: the Redis is renamed aside
   (`<name>-redis-standby`), the Valkey takes the name `<name>`.
3. Every action is written to a **ledger** before and after it happens. Every command reads the
   ledger first, so any command can be re-run and continues where it stopped.
4. The Redis is kept for a grace period; if the app is not healthy on the Valkey, the tool puts
   everything back (**rollback**) and the Redis is still there with its data.

## The sequence

| # | step | command | why | leaves the env? |
|---|---|---|---|---|
| 0 | access | `cf login`, `genesis @<env> b env`, `vault.conf`, `bosh.conf` | every later step calls CF, BOSH and Blacksmith's Vault | — |
| 1 | scan | `run`, `scan-apps`, `list-redis`, `scan-ups`, `merge` | know who uses which Redis, and how | no (names) |
| 2 | plan | `plan` | decide what moves together and in which order | `plan-summary.md` only |
| 3 | name-check | `name-check --fix` | Blacksmith must know the names the tool will change | no |
| 4 | provision | `free-ips.sh`, `provision` | build the Valkeys days ahead, not on the day | counts only |
| 5 | provision-check | `provision-check` | prove each Valkey is real in CF **and** in BOSH | the verdict line |
| 6 | preflight | `preflight`, `dry-run` | the gates, read by eye before touching anything | the verdict line |
| 7 | apply | `apply` + `status` | the cutover, one app at a time, with automatic rollback | TOTAL lines |
| 8 | after | `name-sync`, `status`, hand checks | close the loop, hand the "restart later" list to teams | TOTAL lines |
| 9 | later | `confirm`, `retire` | delete the standby Redis after the grace period | — |

---

## 0. Access — once per bastion, renewed each day

```bash
cd ~/redis-migrate && cat VERSION    # the build you are running
cf curl /v3/info | head -3           # admin login at this foundation
genesis @<env> b env                 # BOSH through genesis; stores the vault session for this terminal
cat runs/<env>/vault.conf runs/<env>/bosh.conf
```

**Why.** Three systems take part: CF (bindings, names), BOSH (is the Valkey VM there), Blacksmith's
Vault (the broker's own copy of each instance name). `vault.conf` and `bosh.conf` tell the tool how
to reach the last two; they are written once per foundation (RUNBOOK §1) and never change.

**Good:** `cf curl` answers JSON; `genesis … b env` prints the director; the two conf files exist.
**Not good:** a prompt for a vault login *inside* a tool run — the tool cannot answer it. Run
`genesis @<env> b env` in that terminal first.

## 1. Scan — who uses which Redis

```bash
cd ~/redis-scan
D=./scan-$(date +%F-%H%M)
bash redis-consumer-discovery.sh run        <env> --path $D   # live connections, seen from the Redis side
bash redis-consumer-discovery.sh scan-apps  <env> --path $D   # bindings, env vars, manifests (CF side)
bash redis-consumer-discovery.sh list-redis <env> --path $D   # which Redis deployments exist in BOSH
bash redis-consumer-discovery.sh scan-ups   <env> --path $D   # user-provided services with copied credentials
bash redis-consumer-discovery.sh merge      <env> --path $D   # -> $D/merged_report.csv
cd ~/redis-migrate
```

**Why two directions.** A binding says an app *may* use a Redis; a live connection says it
*does*. An app can use a Redis with no binding at all (address copied into an env var or a
user-provided service). Only both sides together give the truth, and the differences are the
interesting rows:

| what the merge shows | meaning | who acts |
|---|---|---|
| `cf-bind`, live | the normal case — the tool migrates it | nobody |
| `cf-bind`, not live | bound but idle, or the app is stopped — migrated, maybe never restarted | nobody |
| `static-ref: env-var` / `manifest` / `ups` | the address is copied somewhere; the tool cannot rebind it | the app team, before its wave |
| `static-ref: env-key` | a variable *named* after redis (`REDIS_SERVICE=redis`) — the app picks its binding by hand; after the rebind the label is `valkey` and the lookup is empty | the app team sets it to `valkey` before its wave |
| a bound app that is also `static-ref` | **hazard**: looks safe, is not | the team fixes the copy first |

Names that only configure (`REDIS_CACHE_TTL`, `REDIS_PORT` …) are listed in `env-exempt.txt`
beside the scan script and do not count; `scan-apps` prints the list it used.

**Good:** `merge` ends without `!!` lines; `scan-apps` says `env-exempt: N name(s) …`.
**Not good:** `environment UNREADABLE for N of M app(s)`. A few of thousands: the API timed out on
them; `scan-apps … --retry-errors` redoes only those (a minute, not the whole step). All of them: the
`cf` user cannot read env vars; log in with an admin and run `scan-apps` again. Until then the
static-ref part of the report is incomplete and `merge` says so.

**Leaves the env:** nothing. Every file has app and org names.

## 2. Plan — waves

```bash
bash migrate.sh plan ~/redis-scan/<scan dir>/merged_report.csv \
     --run runs/<env> --services '<ERE of our service names>' --wave-size 10 --max-apps 40
cat runs/<env>/plan-summary.md
column -ts $'\t' runs/<env>/waves.tsv | less -S
```

**Why.** An app bound to two Redis must have both in the same wave (one restart). A Redis
shared by apps of several teams drags all of them into one wave. `plan` computes those groups
(components), fills waves up to `--wave-size` services and `--max-apps` restarts, and orders them
easy first: silent services (no live consumer) → single apps → shared → multi-service chains.
`--services` keeps only our instances (the scan covers the whole foundation).
`--isolate hazard,no-binding,windows` moves components carrying those flags into their own waves,
numbered last, so the ordinary waves wait for no team.

**Good:** the summary's wave table; "excluded" services are the ones `--services` dropped, on
purpose. **Review by eye:** `waves.tsv` — a wave that spans many orgs needs a joint window; a
`hazard` or `no-binding:*` flag is a team action before that wave. The `wave` column can be edited
by hand before provisioning.

**Only some spaces.** `--spaces spaces.txt`, a file with the space names (`dev, test` or one per
line; `org/space` when the name exists in several orgs; `~dev` for every space whose name contains
`dev`, any case, any position). A component is planned only when every service
and app in it is in a listed space; one that reaches outside is held back, listed in `held-back.tsv`,
counted in the summary. Nothing is split and nothing outside the list is touched.

**A second phase.** When an earlier phase stopped part-way, re-scan everything, keep the old run
directory, and plan into a new one with the old as `--done runs/<env>`. What the earlier phase finished
comes along as **wave 0** (`status` shows it, `apply` refuses it), what it started but did not finish is
planned again with its history, and `phase1-check.tsv` names the leftovers to look at (a standby that
still has a consumer). Run `provision-check` right after: it re-reads the wave 0 services too.
RUNBOOK §3a has the details.

**Leaves the env:** `plan-summary.md` (counts only). `waves.tsv`, `held-back.tsv`, `phase1-check.tsv` stay.

## 3. Name-check — Blacksmith's copy of the names

```bash
bash migrate.sh name-check --fix --run runs/<env>
```

**Why.** `cf rename-service` is invisible to Blacksmith; the tool writes the broker's copy of each
renamed instance's name itself (name-sync). Instances imported from the old broker have no name
there at all; `--fix` writes the CF name once so later name-syncs have a root to write to.

**Good:** every service `in sync` (or `UNSET` → written). **Not good:** every service `NO ROOT` —
`vault.conf` reaches the wrong Vault; nothing was written, fix the conf. A `MISMATCH` is never
written over: look at it by hand.

## 4. Provision — the Valkeys, days ahead

```bash
export BOSH_CMD="genesis @<env> b"
bash free-ips.sh --network <services network> --cloud-config <cloud-config name> \
     --plan runs/<env>/waves.tsv --out runs/<env>/free-ips.txt
time bash migrate.sh provision --waves 1-<last> --max-inflight <N> --run runs/<env>
bash migrate.sh provision-status --run runs/<env>
```

**Why ahead.** A Valkey takes 5–10 minutes to build; on the day the window is spent rebinding,
not building. Each service gets one Valkey under the staged name `<name>-valkey-staged`, in the
same space, with the plan from `waves.tsv`. Redis and apps are not touched.

**Why `--max-inflight`, always.** Blacksmith has an hourly cleanup that deletes any create whose
BOSH task has not *started* yet (it mistakes "queued" for "gone"); CF still reports `succeeded`
for a Valkey that never came — a *hollow* Valkey. The gate keeps the number of creates in
progress below the director's free workers (and below Blacksmith's write pool, `max_connections` -- RUNBOOK §4),
so no create ever queues. N = min(pool, free workers). Never restart the broker or the director
while creates are in flight.

**Why `free-ips.sh`.** Every Valkey takes an address in the services subnet; a collision with
something BOSH does not know about (a Lambda, a Transit Gateway ENI) costs ~9 minutes of retries
per create. The script compares free addresses with the creates still to do.

**Good:** the closing line `inventory: … staged N, create-failed 0, not-provisioned 0`;
`provision-status` ends "all provisioned → provision-check". **Stopped halfway** (Ctrl-C, logout):
the issued creates keep building in Blacksmith; wait until `provision-check` shows none `in
progress`, then run the same `provision` again — done ones are adopted, failed ones re-created,
nothing is created twice.

**Leaves the env:** the `time`, the counts line, the `TOTAL` line.

## 5. Provision-check — are the Valkeys real

```bash
genesis @<env> b env
bash migrate.sh provision-check --run runs/<env>
```

**Why.** CF's word is the broker's word, and the broker says `succeeded` for an instance it has
lost. This step reads every Redis and Valkey back from CF **and** lists BOSH deployments once: a
Valkey without a deployment is `HOLLOW`. `apply` refuses a wave without a fresh OK line from this
step — it is a gate, not a courtesy. Run it every idle day and on the morning of the window.

**Good:** the last line `PROVISION-CHECK: OK (n of n ok … 0 hollow, 0 api-errors; bosh: n of n …)`.
**Not good:** `FAIL` — the lines above name each service and print the command to run
(`MISSING` → `provision --wave N`; `HOLLOW` → the purge command, then `provision --wave N`;
`API-ERROR` → fix access and run again; never a pass).

**Leaves the env:** the verdict line.

## 6. Preflight and dry-run — the gates

```bash
bash migrate.sh preflight --wave 1 --run runs/<env>
bash migrate.sh dry-run   --wave 1 --run runs/<env> > runs/<env>/dry-run-wave-1.txt
```

**Why.** Everything that can be known before the first change is checked here: no lock or STOP
file, CF reachable, each Redis present and not shared into other spaces, each Valkey staged under
the right name and plan with a fresh provision-check line, the classic plan visible in the space,
IP headroom, org quota, every app of the wave running, hazard env vars fixed. Then the *blast
radius*: services, restarts, orgs. `dry-run` prints every API call `apply` will make, in order,
with the rollback row after each — read it once per foundation, it is the contract.

**Good:** `PREFLIGHT: OK (n WARN)`. A WARN never blocks; the common one is "app 0/1 RUNNING before
the wave" — it is rebound, not restarted, and comes up on the Valkey when the team next starts it.
**Not good:** `FAIL … -- do not apply`. `--force` exists and is recorded; do not use it on a FAIL
you have not understood.

## 7. Apply — the cutover

```bash
genesis @<env> b env > /dev/null                                            # fresh vault session, this terminal
bash runs/<env>/safe-run.sh "safe get secret/<a redis guid of the wave>:instance_name"   # must print its name
time bash migrate.sh apply --wave 1 --run runs/<env>                # or --waves A-B (a lane)
```

and in another terminal:

```bash
watch -n 5 -c "bash migrate.sh status --run runs/<env>"             # totals, no names
bash migrate.sh status --wave 1 --run runs/<env>                    # per service, per app
```

**What happens, in order.** Preflight again → `Execute wave N now? type yes:` → **services
phase**: Redis renamed to `<name>-redis-standby`, Valkey renamed from `-valkey-staged` to `<name>`,
Blacksmith's copy of both names written → **apps phase**, one app at a time: bind the Valkey,
unbind the Redis, one restart (rolling when the app has several instances), verify (bindings are
Valkey only, app running). A failed bind, unbind or verify **rolls that service back** — names,
bindings, restart — and the wave goes on; three failures in a row stop the wave.

**Why one app at a time.** A failure is then one app, with a clear log, and the rollback is one
service. It is slower; the waves run in parallel lanes (one terminal each) to make up for it.

**Stopping.** `touch runs/<env>/STOP` stops every lane at its next step boundary; Ctrl-C finishes
the current step and exits. Never kill the terminal — a kill between a CF call and its ledger
line is the one thing the tool cannot record. Re-running `apply --wave N` after anything is the
normal way to continue: done steps are skipped.

**Dev only: find every failing app in one pass.** A rollback at the first failed app says nothing
about the service's other apps. `apply --wave N --survey` leaves a failed app as it is, saves its
recent log under `runs/<env>/survey/`, still tries the service's other apps, and rolls the service
back after its last app (or after 3 failed apps, `--survey-max N` to change). Same rollback, same
`status`; the cause names every failed app and its log file. Not for production: a failed app
stays down until its service rolls back. RUNBOOK §7 has the details.

**A rollback happened.** Read the app's log (`cf logs <app> --recent`, or the survey file) against
`ROLLBACK-CAUSES.md` before touching anything — the known causes, each with its signature and
fix. By hand, when a team asks for it:

```bash
bash migrate.sh rollback --wave N --service <name or guid prefix> --reason "<why>" --run runs/<env>
```

**Good:** every service `VERIFIED` in `status --wave N`, `TOTAL` line verified = connections.
**Leaves the env:** the `time`, the `TOTAL` line, the `attention:` block (guids only).

## 8. After each lane

```bash
bash migrate.sh name-sync --waves A-B --run runs/<env>   # until the footer says pending: 0
bash migrate.sh status --run runs/<env>
cf env <an app>                                                   # a valkey binding, no redis
```

**Why.** A name-sync that timed out during the wave is only a pending item, not a failure — this
closes it. The footer "apps rebound but NOT restarted" is the list for the app teams: those apps
are on the Valkey from their next restart; do not "skip" them, they would stay on a Redis that is
retired later.

## 9. Later — confirm, retire

```bash
bash migrate.sh confirm --wave N --service <name> --by <team> --run runs/<env>   # starts the grace clock
bash migrate.sh retire  --wave N --service <name> --run runs/<env>              # deletes the standby Redis
```

**Why a grace period.** Rollback needs the Redis. `retire` first counts the connections still on
the standby and refuses while anyone is connected (a copied credential somewhere), then asks
twice. It is the only irreversible step in the whole path.

---

## What may be pasted out of the environment

| yes — no names inside | no — names inside, stays on the bastion |
|---|---|
| `plan-summary.md` | `waves.tsv`, `components.tsv`, `held-back.tsv`, `phase1-check.tsv`, `merged_report*.csv` |
| the `PROVISION-CHECK:` line, the `PREFLIGHT:` line, the blast-radius line | `provision-check.tsv`, `preflight-wave-N.log`, `inventory.tsv` |
| `provision-status` / `status` TOTAL lines, the `attention:` block (guids) | `status --wave N`, `status/failed.tsv`, the ledger |
| `time` outputs, counts | `dry-run` output, `commands.log` |

## Habits

- `genesis @<env> b env` at the start of every terminal that will run a tool. `provision` and `apply`
  run long: keep that terminal open until the closing line.
- Never pipe `genesis … b …` to `head`; redirect to a file.
- Never `eval "$(genesis … --connect)"` in your own shell.
- `provision-check` the morning of the window, even if it passed yesterday.
- Re-run the command, do not improvise: every command is safe to repeat.
- A rollback is information: find its row in `ROLLBACK-CAUSES.md`, add a row if there is none.
