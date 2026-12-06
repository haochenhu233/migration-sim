# Operator runbook — scan → plan → provision → provision-check → preflight → apply

New to the migration? Start with [`TRAINING.md`](TRAINING.md) (each step and why, no options); this
file is the full reference with every option and every FAIL → action table.

The instructions for one foundation, from the discovery scan to the cutover. Every command is run
on the bastion of that foundation, in `~/redis-migrate` (this directory: `migrate.sh`, `free-ips.sh`,
`example/safe-run.sh`, the three documents, `VERSION`), with `<env>` the genesis environment name.
The scan lives beside it in `~/redis-scan`. The values that differ per foundation (services network
name, cloud-config name, the `--services` pattern) are written down once per foundation in
`runs/<env>/README` by whoever runs it first.

Two files decide everything: **`runs/<env>/waves.tsv`** is the plan (what to migrate, in which
wave) and **`runs/<env>/ledger.jsonl`** is the record (what happened). Every command reads the
ledger before it does anything, so **every command can be re-run** — a re-run continues, it
does not repeat.

---

## 1. Before anything: access and the two config files

Needed on the bastion: an **admin `cf` login** at the foundation (`cf curl /v3/info` answers);
a **vault session for genesis** (the BOSH half of `provision-check` and `free-ips.sh` go through
`genesis @<env> b …`); and `jq`. `provision` and `apply` run for hours: keep their terminal open
until the closing line (a closed terminal is recovered by re-running the same command, see §7).

```bash
cd ~/redis-migrate && cat VERSION      # the build you are running; a newer build replaces the whole directory
mkdir -p runs/<env>

# name-sync: the tool writes Blacksmith's copy of each renamed instance's name through this wrapper
cp -n example/safe-run.sh runs/<env>/safe-run.sh
printf 'SAFE_RUN="bash runs/<env>/safe-run.sh"\n' > runs/<env>/vault.conf
BLACKSMITH_ENV=<env> bash runs/<env>/safe-run.sh "safe get secret/<any redis guid>:instance_name"   # must print that instance's name

# provision-check: the BOSH listing goes through this
printf 'BOSH_CMD="genesis @<env> b"\n' > runs/<env>/bosh.conf

# optional: the operator name the ledger records (default: your login)
export MIGRATE_OP=<name>
```

If the first command answers `invalid option name set: pipefail` or `syntax error near unexpected
token '$'{\r''`, the files arrived with Windows line endings (a copy through a Windows machine or a
browser). Once: `sed -i 's/\r$//' *.sh example/*.sh` — then `bash -n migrate.sh` prints nothing. Hand the
directory over as the tarball, not as single files.

Rules for the genesis BOSH wrapper: **run `genesis @<env> b env` once in the
terminal before `provision-check`** (it stores the vault session; the tool captures output and
cannot answer the login prompt). **Never pipe `genesis … b …` output to `head`** — redirect to a
file. Never `eval "$(genesis … --connect)"` in your own shell; `safe-run.sh` does that inside its
own process.

---

## 2. Scan — who uses which Redis

In the scan directory (`~/redis-scan`; its own reference is `USAGE.md` there), one output directory
per scan day:

```bash
cd ~/redis-scan
D=./scan-$(date +%F-%H%M)
bash redis-consumer-discovery.sh run        <env> --path $D     # live connections (Linux + Windows cells)
bash redis-consumer-discovery.sh scan-apps  <env> --path $D     # bindings, env vars, manifests (the slow part)
bash redis-consumer-discovery.sh list-redis <env> --path $D
bash redis-consumer-discovery.sh scan-ups   <env> --path $D     # user-provided services with copied credentials
bash redis-consumer-discovery.sh merge      <env> --path $D     # -> $D/merged_report.csv
bash owners.sh $D                                                # -> $D/merged_report_owners.csv (for the teams)
cd ~/redis-migrate
```

`RCD_PAR=16` speeds `run` up; `RCD_RESUME=1` continues an interrupted one. To see what changed
between two scans: `bash compare-reports.sh <old>/merged_report.csv <new>/merged_report.csv`.

The tool plans from **`merged_report.csv`** (the owners file is for the teams). An app bound to a
Redis **after** the last scan is not in the plan and is not migrated; it shows up later as drift
and `retire` refuses while it is bound. That is why the last scan is as late as possible
(the morning before `plan`, if the window allows — `plan` is cheap).

What leaves the environment: nothing from the scan (every file has app and org names). The
counts come from `plan-summary.md` in the next step.

---

## 3. Plan — waves

```bash
bash migrate.sh plan ~/redis-scan/<scan dir>/merged_report.csv \
     --run runs/<env> --services '<ERE of our service names>' --wave-size 10 --max-apps 40
cat runs/<env>/plan-summary.md
```

- `--services` keeps only the Redis whose **name** matches (the scan covers the whole
  foundation; for example `'^(payments|orders)-redis-'`). Excluded services are counted in the summary.
- `--wave-size` = services per wave, `--max-apps` = app restarts per wave;
  `--silent-max-apps 120` is the cap for waves made only of silent services (no live consumer).
- An app and every service it is bound to land in the **same wave** (one restart per app).
- `--isolate hazard,no-binding,windows` (any subset) puts the components that carry those flags
  into their own waves, **numbered last**, one class per wave. Use it when the waves run in one
  window: every other wave then carries none of the named classes (name all three for a run that waits for no team); the isolated waves
  run when the pinned refs are fixed (hazard), the hand re-points are done (no-binding), or the
  Windows restart was rehearsed in a sandbox. A whole component moves with its flagged connection — the
  summary's "Isolated waves" table says how many services and apps that is.
- Connections whose method is not `cf-bind` (hardcoded address, UPS) are flagged
  `no-binding:<method>` — the tool cannot rebind them; preflight, dry-run and apply list them as
  **team action**.
- `--spaces <file>` keeps only the spaces listed in the file: names separated by commas or newlines,
  `#` comments allowed, a name is either `space` (that space in every org) or `org/space`. A token
  `~dev` is a pattern: every space whose name contains `dev`, any case, any position, in any org;
  `org/~dev` the same inside one org (the pattern is an ERE, matched against the lower-cased name).
  The file `~dev` alone selects every dev space of the foundation; the rest is a later phase. The decision
  is taken per component, never per row: a component is planned only when **every** service and app in
  it sits in a listed space. A component with one foot outside is **held back** (the warning: a Redis of
  a listed space with a consumer elsewhere, or the reverse), one entirely outside is out of scope.
  Neither is planned; both are written to `held-back.tsv` (names, stays in the env) with the reason,
  and counted in the summary's "Scope" table. A listed name that matches nothing in the report is
  printed on stdout. Combine with `--services` as needed.

Output: `waves.tsv` (the plan, names inside — stays in the env), `components.tsv`,
`plan-summary.md` (**aggregates only — the file to paste out**), and with `--spaces` `held-back.tsv`.

### 3a. A second phase on top of a half-finished one — `--done`

When a previous phase stopped part-way (some services cut over, some rolled back, Valkeys staged for
some), re-scan the **whole** foundation, keep the old run directory as it is, and plan the new phase
into a **new** run directory with the old one as `--done`:

```bash
bash migrate.sh plan ~/redis-scan/<new scan>/merged_report.csv --run runs/<env>-2 --done runs/<env> \
     --spaces runs/<env>-2/spaces.txt --services '<ERE>' --wave-size 10 --max-apps 40
bash migrate.sh status --run runs/<env>-2                 # wave 0 = what the previous phase finished
bash migrate.sh provision-check --run runs/<env>-2        # re-reads every wave 0 service from CF and BOSH
```

What `--done` does, from the old ledger and plan:

- A service is **finished** when both renames stand and every bound app's last event is `verify ok`
  (confirmed and retired ones included). Its rows leave the new report (its standby has no consumer);
  its old plan rows are carried into the new `waves.tsv` as **wave 0** with the flag `phase1`, and its
  ledger lines are imported with wave 0. `status` shows them; `status --wave 0` lists them; `confirm`,
  `retire` and `rollback --wave 0 --service X` work on them, so the close-out of the previous phase
  happens in the new directory. `apply`, `provision`, `preflight` and `dry-run` refuse wave 0.
- A service the old phase **touched but did not finish** (rolled back, staged only, half done) is planned
  again from the new report under its base name, flagged `phase1-open`, and its old ledger lines come
  along under the new wave number: `status --wave N` shows the rollback, and `apply` redoes everything
  after it, adopting the staged Valkey it finds. One that is not in the new plan (held back or out of
  scope by `--spaces`, excluded by `--services`, gone from the report) is carried in wave 0 as well, flag
  `phase1-open`, with its history, and listed in `phase1-check.tsv` with the reason: nothing of the
  record is lost, and the next phase's `--done` plans it again from this directory.
- A standby still carrying a consumer (an app or an external connection on `<name>-redis-standby`) and a
  standby the record does not know are listed in `phase1-check.tsv` and counted; `retire` would refuse
  the first kind anyway.
- The summary gets a "Previous phase" table (counts only). With `--spaces`, wave 0 rows also carry
  `scope:in` or `scope:out`, and the table says how many finished services are in the listed spaces.

Rules: the new run directory must have no ledger yet (the import happens once); the old directory is
then an archive — do not run `confirm` or `retire` there any more. A `plan` without `--done` into a
directory whose ledger holds an imported record is refused; into one with an ordinary ledger it prints
a warning: the ledger's wave numbers belong to the previous plan. A `rollback --wave 0` works and makes
that service open again; it comes back into a plan at the next re-scan + `--done`. Rows of a Valkey
deployment in the report (a scan with `RCD_INCLUDE_VALKEY`, or the migrated apps seen from the Valkey
side) are never planned; the summary counts them.

Review `waves.tsv` by eye: a service that spans several teams needs a joint window; a
`hazard` flag means a bound app also hardcodes the address (the team fixes the env var before
its wave). The `wave` column can be edited by hand before `provision`.

### 3b. Blacksmith's copy of the names — `name-check --fix`

Instances imported from an older broker have **no `instance_name`** in their
Blacksmith Vault root: no name in the broker UI, and `apply`'s name-sync would refuse them.
Once after `plan`, with the vault session fresh (`vault.conf` as in section 2):

```bash
bash migrate.sh name-check --fix --run runs/<env>          # every wave; or --waves A-B
```

One `safe` call per wave (≈ 30 s), one more for the seeds. Per service: `in sync`, `UNSET` (root
present, key missing → `--fix` writes the CF name and reads it back), `NO ROOT` (never written:
not this broker's instance, or `SAFE_RUN` reaches the wrong Vault — if **every** service says so,
fix `vault.conf`), `MISMATCH` (the broker holds another name — never written; look by hand).
A dead vault session is reported as such and nothing is recorded. `preflight` WARNs on anything
not in sync and on waves never checked; it does not block. Without `name-check`, `apply` still
seeds an unset root with the standby name.

If a ledger from an earlier plan is in the run dir, do not plan over it: for a second phase use
`--done` into a new run dir (3a); for a plan that replaces a never-applied one, move the ledger aside
first (`mv runs/<env>/ledger.jsonl runs/<env>/ledger-<date>.jsonl`), since its wave numbers belong to
the old plan and `status --wave N` would mix them.

---

## 4. Provision — the Valkeys, days ahead

Before the first provision on a foundation: every non-BOSH address in the services subnets
(Transit Gateway attachment, endpoints, ELB, RDS) must be in the cloud-config `reserved` list —
`free-ips.sh` cannot see them, and a collision costs ~9 min of CPI retries per create
(seen: a Transit Gateway attachment that BOSH did not know about).

```bash
export BOSH_CMD="genesis @<env> b"
bash free-ips.sh --network <services network> --cloud-config <cloud-config name> \
     --plan runs/<env>/waves.tsv --out runs/<env>/free-ips.txt       # free IPs vs Valkeys to create
time bash migrate.sh provision --waves 1-<last> --max-inflight <N> --run runs/<env>
bash migrate.sh provision-status --run runs/<env>            # ledger view: per wave staged / create-failed / not-provisioned
column -ts $'\t' runs/<env>/inventory.tsv | less -S                   # the client's review list (names inside)
```

**`--max-inflight <N>` — always, and N = the director's free workers.** Blacksmith deletes the index line
of any create whose deploy task is still *queued* when its hourly sweep ticks; CF then reports
`succeeded` for a Valkey that never came (a "hollow" Valkey). A task that has a worker is listed within
seconds, so the rule is "never more creates alive than workers": the next create is issued only when
fewer than N Valkey creates are still `in progress` in CF — this run's, a killed run's, anyone's. N must also fit
**Blacksmith's own write pool** — every create takes one of `bosh.max_connections` slots (default **4**) and a
create waiting for a slot is exposed to the sweep exactly like a queued task (seen: 13 hollow at N=10 with
the default pool; 0 at pool 16 / N=15). So: `--max-inflight` ≤ `max_connections` ≤ the director's
free workers. The pool key is not in the release template — set it by hand on the Blacksmith VM
(`max_connections: 16` under `bosh:` in `/var/vcap/jobs/blacksmith/config/blacksmith.conf`, then `monit
restart blacksmith` with nothing in flight) and **re-check it the day before the window**: a Blacksmith deploy
resets it to 4. N = min(pool, workers minus other load): 20 workers idle, pool 16 → 15; 8 batch jobs running → 10.
One `provision` per director at a time. No broker or director restart while
creates are in flight (a broker restart moves the tick; a director restart kills queued tasks). The
per-wave line says how often the gate waited; "not issued … (--max-inflight N)" lines mean the count
never dropped within `INFLIGHT_TIMEOUT` (default 1500 s) — `provision` again later creates the rest.

What `provision` does: for every service of those waves, one Valkey under the staged name
`<name>-valkey-staged`, same space, the plan from `waves.tsv`. Redis and apps are not touched.
Creates are issued one at a time as Blacksmith sees it (a few seconds apart); the builds
overlap. A wave of 10 takes about one Valkey build (~5–10 min) plus the spacing.

If it stops halfway (Ctrl-C, logout, API error): the creates already issued keep running in
Blacksmith. Run `provision-check` (next section) — an instance still building is named with
`create in progress`. **Wait until none says in progress**, then run the same `provision` again:
finished ones are adopted, the rest created. Nothing is created twice. A create that failed is
recorded; the re-run creates it again.

`provision-status` closes with either "N still without a usable valkey → provision again" or
"all provisioned → provision-check".

Paste out: the `time`, the `TOTAL` line of `provision-status`, the counts line at the end of
`provision` (`staged / cut-over / not-provisioned / create-failed / drift`).

---

## 5. Provision-check — are the Valkeys real (run it every day until the window)

```bash
genesis @<env> b env                                       # stores the vault session for this terminal
bash migrate.sh provision-check --run runs/<env>  # all waves; --waves A-B or --wave N for a part
```

Read-only. For every service of the plan it reads the Redis and its Valkey back from CF (same
space, same plan name, create succeeded, right name) **and** reads `bosh deployments` once: a
Valkey CF calls "succeeded" without a BOSH deployment is **HOLLOW** — Blacksmith has lost it, a
bind would fail "deployment not found". The verdict line is the last
line and the one to paste out:

```
PROVISION-CHECK: OK (n of n ok: s staged, c cut-over; 0 missing, 0 mismatched, 0 hollow, 0 api-errors; bosh: n of n valkeys have a deployment)
```

`FAIL` → the lines above it name each service with its problem and the command to run:

| result | meaning | do |
|---|---|---|
| `MISSING` | no Valkey (never created, or gone from CF) | `provision --wave N` again |
| `… create in progress` | a killed run's create still building | wait, check again, then `provision` |
| `MISMATCH` | other space / plan / name | look at it by hand; usually a hand-made instance |
| `HOLLOW` | CF says succeeded, BOSH has no deployment | the purge command printed in the line (`cf curl -X DELETE '/v3/service_instances/<guid>?purge=true'`), then `provision --wave N`, then check again |
| `API-ERROR` | CF or BOSH did not answer, or the listing came from the wrong director | fix access, run again — never a pass |

Three rules that make this step mandatory, not optional:

1. **`apply` refuses a wave whose services have no fresh OK line** (`preflight` FAIL "no
   provision-check line" / "did not see a BOSH deployment" / "older than the valkey's create").
   `--no-bosh` exists for a bastion without BOSH access but does **not** satisfy that gate.
2. A run for `--wave N` **replaces only wave N's lines** in `runs/<env>/provision-check.tsv`;
   the other waves keep theirs.
3. The check is cheap (one BOSH listing, two CF reads per service) — run it on each idle day and
   on the morning of the window. A Valkey that disappears between provisioning and the window is
   found here, not at `apply`.

The TSV has names inside and stays in the env; the verdict line has none.

---

## 6. Preflight — the gates, read by eye once per lane

```bash
bash migrate.sh preflight --wave 1 --run runs/<env>
bash migrate.sh dry-run   --wave 1 --run runs/<env> > runs/<env>/dry-run-wave-1.txt   # every API call, rollback row after each
```

`PASS` / `WARN` / `FAIL` lines, then the **blast radius** (services, Valkeys still to create,
app restarts, orgs, hazards) and the verdict `PREFLIGHT: OK (n WARN)` or
`PREFLIGHT: n FAIL … -- do not apply`. `apply` runs the same preflight itself before each wave
and stops on any FAIL or on a missing verdict; `--force` overrides and is recorded — do not use
it to get past a FAIL you have not understood.

What it checks, and what to do on a FAIL:

| check | FAIL → |
|---|---|
| no lock, no `STOP` file, ledger parses | a lock from a dead run: look at `runs/<env>/wave-N.lock`, remove by hand only if that process is gone; `rm runs/<env>/STOP` |
| cf API reachable | `cf login` |
| each Redis: present, not shared into other spaces, no pending operation; standby name free | a `create failed` instance under a production name is a leftover — the tool names it |
| each Valkey: staged under its name and plan; an unknown staged instance | `provision --wave N` (adopts it) |
| **hollow gate**: fresh OK + `bosh=present` line per Valkey | section 5 |
| classic plan visible in the space | `cf enable-service-access valkey -o <org>` |
| IP headroom ≥ Valkeys still to create | `free-ips.sh` again (`free-ips.txt` older than 24 h is a WARN); services already staged need none |
| quota in each org | the org's quota (`cf quota`) |
| every app in the wave running | `STOPPED`, or **some instances not RUNNING before the wave** (crashed app): a WARN — the app is rebound, not restarted, verified on bindings only; it comes up on the Valkey when the team next restarts it. FAIL only when it is *partly* running **and** its Redis is a datastore (its live instance would keep writing to the standby Redis): fix it or `cf stop` it before the wave |
| hazard apps' env fixed, pipeline pairs complete | team action |

A WARN never blocks. A service **without a Valkey** yet gives a WARN ("apply creates it today")
— allowed, but see the resume rule in section 7.

---

## 7. Apply — the cutover

One terminal per lane; a lane is a range of waves run back-to-back.

When a service rolls back, read the app's log against **[`ROLLBACK-CAUSES.md`](ROLLBACK-CAUSES.md)**
before touching anything: every rollback so far is one of six causes there, with its signature, its
pre-wave check and its fix. Add the row the day a seventh appears.

First, in each lane's window, renew the vault session and prove the name-sync wrapper works —
genesis's session from the day before has expired by now, and the wrapper cannot ask for a login
while the tool captures its output (seen once: every name-sync of a pass failed that way, the
cutover itself unaffected):

```bash
genesis @<env> b env > /dev/null
bash runs/<env>/safe-run.sh "safe get secret/<a redis guid of the wave>:instance_name"   # must print its name
```

```bash
# lane A                                                        # lane B (another terminal)
time bash migrate.sh apply --waves 1-3 --run runs/<env>  time bash migrate.sh apply --waves 4-6 --run runs/<env>
```

Each wave: preflight → `Execute wave N now? type yes:` → the **services phase** (Redis renamed
to `<name>-redis-standby`, Valkey renamed from `-valkey-staged` to `<name>`, Blacksmith's copy of
both names set) → the **apps phase**, one app at a time (bind Valkey → unbind Redis → one restart,
rolling for several instances → verify: bindings are Valkey only and the app is running). A
verify, bind or unbind failure **rolls that service back** (names and bindings, restart) and the
wave goes on; **three failures in a row stop the wave** and the lane.

Watch from a third terminal — totals only on the first screen, names only with `--wave N`:

```bash
watch -n 5 -c "bash migrate.sh status --run runs/<env>"
bash migrate.sh status --wave 1 --run runs/<env>
```

Stopping: `touch runs/<env>/STOP` halts every lane at its next step boundary (issued creates
are still waited for; a service given up on gets its names back). Ctrl-C finishes the current
step, records it and exits; at a question (`type yes`, `done`/`skip`) Ctrl-C answers no. **Do not kill the terminal** — a kill between a CF call and its
ledger line is the one thing the tool cannot record; the next `apply` finds the state in CF
(a binding `in progress` is waited for, a failed one deleted, a Redis already renamed is
recorded) but slower.

Day-of creates: a service without a staged Valkey is created inside `apply`. **If that wave stops
and is resumed, the resumed `apply` fails preflight for those services** (no provision-check line
newer than the create): run `provision-check --wave N`, then `apply --wave N` again. BOSH access
is therefore needed on the day of the window too.

Re-running `apply --wave N` after anything (stop, rollback, fix) is the normal way to continue:
done steps are skipped, undone ones redone, one app at a time.

### Survey mode — `apply --survey` (non-production environments only)

A rollback at the first failed app tells nothing about the service's other apps: nine siblings
that never tried. When the goal of a pass is to find **every** app that cannot start on the Valkey
(dev, before the teams are asked), add `--survey`:

```bash
time bash migrate.sh apply --wave N --survey --run runs/<env>                 # cap: 3 failed apps per service
time bash migrate.sh apply --wave N --survey --survey-max 5 --run runs/<env>
```

What changes, and only this: a **restart or verify failure** no longer rolls the service back at
once. The failed app is left as it is (crash-looping, bound to the Valkey), its recent log is saved
to `runs/<env>/survey/wave-N-<app guid8>.log`, and the service's other apps are still bound,
restarted and verified, each with its own verdict. The service rolls back, names first, exactly as
today, as soon as its last app of the wave has been tried, or at once after `--survey-max` failed
apps (default 3; three logs show the pattern, and if the Valkey itself is the problem the cap
limits the loss), or when the wave halts or stops. The rollback's cause reads `survey: K of N
bound apps in the plan failed: <app> (restart, log survey/wave-N-<guid8>.log (120 lines)), …`
— N is the service's apps the tool restarts (team-action apps excluded), apps not tried this run
included — and `status --wave N` shows it in the `attention:` block. The log file is the latest
run's: a second `--survey` pass of the same wave overwrites it. Bind and unbind failures still
roll back at once; datastore services are never surveyed (their siblings would write to the
Valkey for longer and the rollback discards it), and their failures count toward the
three-in-a-row stop as today; surveyed failures do not.

The price: a failed app stays down until its service rolls back, a few minutes per sibling
(a sibling that also fails costs the full restart wait). A process kill between a surveyed
failure and that deferred rollback leaves the service with its names swapped for minutes rather
than seconds; the next `apply --wave N` resumes it exactly as after a kill between a restart
failure and today's rollback. Not for production. The survey logs stay in the run directory;
nothing in them is pasted out of the environment. The log read (log-cache by app guid) has not
run against a live foundation yet: on the first dev use, open one saved file and check it holds
the app's crash lines before trusting the next ones.

### What the dashboard phases mean

| phase | meaning | do |
|---|---|---|
| `STAGED` / `MIGRATING` / `VERIFIED` | as it says; `VERIFIED` = every app on the Valkey | nothing |
| `FAILED(<step>:fail)` | a step failed; the service was rolled back if a bind/unbind/verify | `status --wave N` for the note, fix, `apply --wave N` |
| `BLOCKED(bind-valkey:blocked)` | the app is bound to a neighbouring service whose names are stuck; the app was not touched | roll back the stuck neighbour (`NAMES-STUCK` below), then `apply --wave N` |
| `ROLLED-BACK` | the service is back on Redis, names back | read the reason in the ledger; a Valkey problem → section 5 |
| `NAMES-STUCK` | a rollback could not put a name back (Redis still `-redis-standby`) | `rollback --wave N --service <name> --reason "…"` again; it also restarts the apps it had rebound |
| `attention:` block | every failed/blocked/rolled-back pair, guids only | the rows to act on; `runs/<env>/status/failed.tsv` has the notes |
| `name-sync pending: n` | Blacksmith's copy of n names not set yet (a `safe` call timed out) | section 9 |

### Rolling back by hand

```bash
bash migrate.sh rollback --wave N --service <name>           --reason "<why>" --run runs/<env>
bash migrate.sh rollback --wave N --service <name> --app <app> --reason "<why>" --run runs/<env>   # one app
```

`--service` takes a name **or a guid prefix** (`--service 9099605a`). A name is unique per space, not per
wave: when two spaces hold a service of the same name (a shared instance's consumers, or just a common
name), the name matches both and every command refuses with the two prefixes to choose from — use the
prefix.

Names go back first (Valkey → `-valkey-staged`, Redis → `<name>`), then every app of the service
is rebound to the Redis, unbound from the Valkey and restarted. Ctrl-C is ignored for the whole
service rollback. Several services of one app: roll back in chain order away from the broken one,
then run the first one once more. `--yes` skips the prompt.

---

## 8. After each lane

```bash
bash migrate.sh status --run runs/<env>                  # TOTAL line, attention block
bash migrate.sh name-sync --waves 1-6 --run runs/<env>   # until the footer says pending: 0
```

Hand check a few apps (`cf env <app>` shows a `valkey` binding and no `redis`; the app's own
health endpoint). The silent services' STOPPED apps stay STOPPED — they pick the Valkey up when
the team starts them. The same goes for apps that were already crashed before their wave:
`status` lists both kinds in the footer "apps rebound but NOT restarted" — hand that list to the
app teams ("your app is on the Valkey from its next restart; please fix and restart it within the
grace period"). Do not "skip" such an app instead: it would stay bound to a Redis that is renamed
now and retired later.

Paste out per lane: the `time`, the `TOTAL` line of `status`, the `attention:` block if any
(guids, no names), and the numbers lines below (none has a name in it):

```bash
bash migrate.sh status --run runs/<env> > runs/<env>/summary.txt
jq -r 'select(.step=="create-valkey" and .outcome=="ok") | .ms' runs/<env>/ledger.jsonl | sort -n | awk '{a[NR]=$1} END {print "create ms: min", a[1], "median", a[int(NR/2)+1], "max", a[NR]}'
jq -r 'select(.step=="verify" and .outcome=="ok") | .ms' runs/<env>/ledger.jsonl | wc -l          # apps verified
jq -r 'select(.step=="name-sync") | .ms' runs/<env>/ledger.jsonl | sort -n | tail -1              # slowest name-sync, ms
```

---

## 9. Later: confirm, retire

The standby Redis keep running for the grace period (default 14 days). `confirm --service Y
--by <team>` records the team's sign-off and starts the clock; `retire --service Y` deletes the
standby Redis — it first counts the connections still on it and refuses while anyone is
connected (an app with copied credentials), then asks twice. The only irreversible step.

---

## What may be pasted out of the environment

| yes — no names inside | no — names inside, stays on the bastion |
|---|---|
| `plan-summary.md` | `waves.tsv`, `components.tsv`, `held-back.tsv`, `phase1-check.tsv`, `merged_report*.csv` |
| the `PROVISION-CHECK:` line, the `PREFLIGHT:` line, the blast-radius line | `provision-check.tsv`, `preflight-wave-N.log`, `inventory.tsv` |
| `provision-status` / `status` TOTAL lines, the `attention:` block (guids) | `status --wave N`, `status/failed.tsv`, the ledger |
| `time` outputs, the ms numbers lines, counts | `dry-run` output, `commands.log` |
