#!/usr/bin/env bash
# case-survey.sh -- offline cases for `apply --survey [--survey-max N]` (int NP dev phase, 2026-12-06): a restart/verify
# failure no longer rolls the service back at once -- the failed app is left as it is, the service's other apps are still
# tried (each with its own verdict), and the service rolls back after its last app of the wave, after --survey-max failed
# apps, or when the wave halts. Fixture test/fixtures/waves-chain.tsv, apps loop order: a-9 (svc-9), a-49 (9+8), a-8 (8),
# a-28 (8+7), a-7 (7), a-57 (7); last app of svc-9 = a-49 (2nd), of svc-8 = a-28 (4th), of svc-7 = a-57 (6th).
# Usage: bash migrate/test/case-survey.sh [workdir]. PASS/FAIL per check; exit 1 on any FAIL.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; M="$HERE/../migrate.sh"; W="${1:-$(mktemp -d)}"; mkdir -p "$W"
export CF_CMD="$HERE/cf-fake" BOSH_CMD="$HERE/bosh-fake" JOB_POLL=0 SOAK=0 MIGRATE_OP=test RESTART_TIMEOUT=2
fails=0; pass(){ echo "PASS  $1"; }; fail(){ echo "FAIL  $1"; fails=$((fails+1)); }
check(){ if eval "$2"; then pass "$1"; else fail "$1 -- [$2]"; fi; }
newrun(){ R="$W/$1"; rm -rf "$R"; mkdir -p "$R"; cp "$HERE/fixtures/waves-chain.tsv" "$R/waves.tsv"
  export CFFAKE_STATE="$R/cf.json" SAFEFAKE_STATE="$R/safe"; "$CF_CMD" seed "$R/waves.tsv" > /dev/null
  printf 'SAFE_RUN="%s"\n' "$HERE/safe-fake" > "$R/vault.conf"
  bash "$M" provision --wave 1 --yes --run "$R" > "$R/prov.log" 2>&1; bash "$M" provision-check --wave 1 --run "$R" > "$R/pc.log" 2>&1; }
ledger(){ jq -r "$1" "$R/ledger.jsonl" 2>/dev/null; }
nev(){ ledger "select(.step==\"$1\" and .outcome==\"$2\"${3:+ and $3}) | .service" | wc -l | tr -d ' '; }
siname(){ jq -r --arg g "$1" '.si[$g].name // "GONE"' "$CFFAKE_STATE"; }
restarts(){ jq -r --arg g "$1" '.restarts[$g] // 0' "$CFFAKE_STATE"; }
bound(){ jq --arg a "$1" --arg s "$2" '[.bind[]|select(.app==$a and .si==$s)]|length' "$CFFAKE_STATE"; }   # bound <app> <si> -> 0/1
vkof(){ ledger "select(.service==\"$1\" and .step==\"create-valkey\" and .outcome==\"ok\") | .note" | grep -oE '[0-9a-f-]{36}' | tail -1; }
G7=d3acf6c9-f3e7-55b7-a03d-85a31138daed; G8=81b5df7b-0956-52fd-abae-489a4a3cf5fb; G9=2bd2f594-d863-5f1b-8fd6-7ef66f006e5f
A9=59e78dba-0ead-51a3-89ad-025963e2b75e; A49=b9394f71-478b-5bf8-a7ca-38836735a72c; A8=b3755176-489d-5a39-8894-a31bf2478b17
A28=92bf25f7-ae91-5364-aa6b-4107f958fa90; A7=7d747e4d-a281-591b-80e4-aec211d5196f; A57=171732b1-7fdc-57fd-a61e-c2d9a8cedd67
NAMED="$A9:svc-9,$A49:svc-9,$A8:svc-8,$A28:svc-8,$A7:svc-7,$A57:svc-7"   # each app looks its FIRST service up by name
export CFFAKE_NAMED="$NAMED" SURVEY_LOGS_CMD="$HERE/logs-fake"
S9=$(printf '%s' "$G9" | cut -c1-8); S8=$(printf '%s' "$G8" | cut -c1-8); S7=$(printf '%s' "$G7" | cut -c1-8)

echo "== S: first app of svc-9 fails -> its sibling is still migrated, svc-9 rolls back after its last app, the cause names the app and its log"
newrun S; V9=$(vkof $G9)
CFFAKE_CRASH=$A9 bash "$M" apply --wave 1 --yes --survey --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "S1 exit 0; header says survey=on; wave-start note carries the cap" "[ $rc = 0 ] && grep -q 'survey=on' '$R/apply.log' && [ $(nev wave-start ok "(.note|test(\", survey max 3$\"))") = 1 ]"
check "S2 a-9: restart fail recorded, NOT rolled back at once (said so), log saved with 3 lines" "[ $(nev restart fail ".app==\"$A9\"") = 1 ] && grep -q 'survey: a-9 left as it is; svc-9 goes on with its other apps (1 of max 3 failed)' '$R/apply.log' && [ -s '$R/survey/wave-1-59e78dba.log' ] && [ $(wc -l < "$R/survey/wave-1-59e78dba.log" | tr -d ' ') = 3 ]"
check "S3 a-49 (the sibling, 9+8) was bound to svc-9's valkey, restarted and verified on BOTH services before the rollback" "[ $(nev verify ok ".app==\"$A49\" and .service==\"$G9\"") = 1 ] && [ $(nev verify ok ".app==\"$A49\" and .service==\"$G8\"") = 1 ]"
cause='survey: 1 of 2 bound apps in the plan failed: a-9 (restart, log survey/wave-1-59e78dba.log (3 lines))'
check "S4 svc-9 rolled back with the survey cause: a-49 rollback ok (rebind + unbind + restart), a-9 rollback fail (still crashing)" "[ $(nev rollback ok ".app==\"$A49\" and .service==\"$G9\" and (.note|startswith(\"cause: $cause; \")) and (.note|test(\"rebind redis \\\\+ unbind valkey \\\\+ restart$\"))") = 1 ] && [ $(nev rollback fail ".app==\"$A9\" and .service==\"$G9\" and (.note|startswith(\"cause: $cause; \"))") = 1 ]"
tsv=$(ledger "select(.step==\"verify\" and .app==\"$A49\" and .service==\"$G9\") | .ts" | tail -1); tsr=$(ledger "select(.step==\"rollback\" and .app==\"$A49\" and .service==\"$G9\") | .ts" | tail -1)
check "S5 the rollback came AFTER the sibling's verify (deferred, not at once); said 'SURVEY svc-9 ... 1 of 2 bound apps in the plan failed'" "[ \"$tsv\" \\< \"$tsr\" ] || [ \"$tsv\" = \"$tsr\" ] && grep -q '!! SURVEY svc-9 (2bd2f594): 1 of 2 bound apps in the plan failed -- its last app of the wave has been tried; rolling it back now' '$R/apply.log'"
check "S6 names back for svc-9 (redis svc-9, valkey staged); a-49 bound to the redis svc-9 and to svc-8's valkey; svc-7 and svc-8 fully verified" "[ \"$(siname $G9)\" = svc-9 ] && [ \"$(siname $V9)\" = svc-9-valkey-staged ] && [ $(bound $A49 $G9) = 1 ] && [ $(bound $A49 $V9) = 0 ] && [ $(nev verify ok ".service==\"$G8\"") = 3 ] && [ $(nev verify ok ".service==\"$G7\"") = 3 ]"
check "S7 wave-end: 1 service needs attention; no circuit breaker" "[ $(nev wave-end ok '(.note|startswith("1 service(s)"))') = 1 ] && ! grep -q 'circuit breaker' '$R/apply.log'"
bash "$M" status --wave 1 --run "$R" > "$R/status.log" 2>&1
check "S8 status: svc-7/svc-8 VERIFIED, svc-9 needs attention, the attention block shows the survey cause" "[ $(grep -c ' VERIFIED ' "$R/status.log") = 2 ] && grep -qE 'svc-9 .* (ROLLED-BACK|ATTENTION)' '$R/status.log' && grep -q 'survey: 1 of 2 bound apps in the plan failed: a-9' '$R/status.log'"
bash "$M" apply --wave 1 --yes --run "$R" > "$R/apply2.log" 2>&1; rc=$?
check "S9 apply again (no --survey, app fixed): svc-9 migrates like after any rollback (a-9 and a-49 verified on it); exit 0" "[ $rc = 0 ] && [ $(nev verify ok ".service==\"$G9\"") = 3 ] && [ \"$(siname $V9)\" = svc-9 ]"

echo "== L: the log capture fails -> said and recorded in the cause, the survey itself goes on"
newrun L
LOGSFAKE_FAIL=$A9 CFFAKE_CRASH=$A9 bash "$M" apply --wave 1 --yes --survey --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "L1 'log capture failed: ...' in the output and in the rollback cause; no log file; a-49 still migrated and rolled back; exit 0" "[ $rc = 0 ] && grep -q '!! survey: log capture of a-9 failed: logs-fake: log-cache answered 503' '$R/apply.log' && [ $(nev rollback ok ".app==\"$A49\" and .service==\"$G9\" and (.note|test(\"^cause: survey: 1 of 2 bound apps in the plan failed: a-9 \\\\(restart, log capture failed: logs-fake: log-cache answered 503 for \"))") = 1 ] && [ ! -e '$R/survey/wave-1-59e78dba.log' ]"
newrun L2
SURVEY_LOGS_CMD= CFFAKE_CRASH=$A9 bash "$M" apply --wave 1 --yes --survey --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "L2 without the seam the real path is tried: the fake has no / and no oauth-token -> 'cf curl / has no log_cache link' recorded, nothing else changes" "[ $rc = 0 ] && [ $(nev rollback ok ".app==\"$A49\" and .service==\"$G9\" and (.note|test(\"log capture failed: cf curl / has no log_cache link\"))") = 1 ]"

echo "== M: a multi-bound app (9+8) fails -> both its services are surveyed, each rolls back after ITS last app; svc-7 unaffected"
newrun M; V8=$(vkof $G8)
CFFAKE_CRASH=$A49 bash "$M" apply --wave 1 --yes --survey --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "M1 a-49 restart fail under svc-9 and svc-8; a-9 (before it) verified on svc-9" "[ $rc = 0 ] && [ $(nev restart fail ".app==\"$A49\"") = 2 ] && [ $(nev verify ok ".app==\"$A9\"") = 1 ]"
check "M2 svc-9 rolled back right after a-49 (its last app): 'survey: 1 of 2 bound apps in the plan failed: a-49 (restart, log ...)'; a-9 rolled back ok" "[ $(nev rollback ok ".app==\"$A9\" and .service==\"$G9\" and (.note|startswith(\"cause: survey: 1 of 2 bound apps in the plan failed: a-49 (restart, log survey/wave-1-b9394f71.log (3 lines)); \"))") = 1 ]"
check "M3 svc-8 went on: a-8 and a-28 bound, restarted, verified on it; then rolled back after a-28 (its last app): 'survey: 1 of 3 bound apps in the plan failed: a-49'" "[ $(nev verify ok ".service==\"$G8\"") = 2 ] && [ $(nev rollback ok ".service==\"$G8\" and (.note|startswith(\"cause: survey: 1 of 3 bound apps in the plan failed: a-49 (restart\"))") = 2 ] && [ \"$(siname $V8)\" = svc-8-valkey-staged ]"
check "M4 svc-7 migrated (a-28 verified on it before svc-8's rollback restarted it; a-7, a-57 verified); status VERIFIED for svc-7 only" "[ $(nev verify ok ".service==\"$G7\"") = 3 ] && [ $(bash "$M" status --wave 1 --run "$R" | grep -c ' VERIFIED ') = 1 ]"

echo "== C: --survey-max caps the failed apps per service -> rollback at once, the service's later apps are left on the redis"
newrun C; V9=$(vkof $G9)
CFFAKE_CRASH=$A9 bash "$M" apply --wave 1 --yes --survey --survey-max 1 --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "C1 cap 1: a-9 fails -> rolled back at once ('the cap of 1 failed apps is reached'); a-49 'survey cap reached -- app left on redis for it' for svc-9, migrated on svc-8" "[ $rc = 0 ] && grep -q 'SURVEY svc-9 (2bd2f594): 1 of 2 bound apps in the plan failed -- the cap of 1 failed apps is reached' '$R/apply.log' && grep -q 'svc-9: survey cap reached -- app left on redis for it' '$R/apply.log' && [ $(nev verify ok ".app==\"$A49\" and .service==\"$G9\"") = 0 ] && [ $(nev verify ok ".app==\"$A49\" and .service==\"$G8\"") = 1 ] && [ $(bound $A49 $G9) = 1 ] && [ $(bound $A49 $V9) = 0 ]"
check "C2 the rollback ran once (a-9 rollback fail once, no second rollback at the end), names back" "[ $(nev rollback fail ".app==\"$A9\"") = 1 ] && [ $(nev rollback ok ".service==\"$G9\"") = 0 ] && [ \"$(siname $G9)\" = svc-9 ]"
newrun C3
CFFAKE_CRASH=$A7,$A57 bash "$M" apply --wave 1 --yes --survey --survey-max 2 --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "C3 cap 2 on svc-7: a-7 fails (1 of max 2), a-57 fails -> cap -> rollback; cause lists both apps; a-28 (verified on svc-7 earlier) rolled back once" "[ $rc = 0 ] && grep -q 'svc-7 goes on with its other apps (1 of max 2 failed)' '$R/apply.log' && [ $(nev rollback ok ".app==\"$A28\" and .service==\"$G7\" and (.note|startswith(\"cause: survey: 2 of 3 bound apps in the plan failed: a-7 (restart, log survey/wave-1-7d747e4d.log (3 lines)), a-57 (restart, log survey/wave-1-171732b1.log (3 lines)); \"))") = 1 ] && [ $(nev rollback ok ".app==\"$A28\" and .service==\"$G7\"") = 1 ]"

echo "== D: a DATASTORE service is never surveyed -> today's rollback at once, even with --survey"
newrun D
awk -F'\t' -v OFS='\t' 'NR>1 && $3=="svc-7" {$12="datastore"} {print}' "$HERE/fixtures/waves-chain.tsv" > "$R/waves.tsv"
printf '#!/usr/bin/env bash\nexit 0\n' > "$R/copy-data.sh"   # the copy-data hook (a datastore service asks for one)
CFFAKE_CRASH=$A7 bash "$M" apply --wave 1 --yes --survey --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "D1 a-7 fails on svc-7 (datastore): 'not surveyed, rolled back now'; cause is today's; a-57 'service skipped earlier'; no survey line for svc-7" "[ $rc = 0 ] && grep -q 'survey: svc-7 is a DATASTORE service -- not surveyed, rolled back now' '$R/apply.log' && [ $(nev rollback ok ".service==\"$G7\" and (.note|startswith(\"cause: restart of a-7 failed: instances 0/1 after 2s; \"))") = 1 ] && grep -q 'svc-7: service skipped earlier -- app left on redis for it' '$R/apply.log' && ! grep -q 'SURVEY svc-7' '$R/apply.log'"
check "D2 the log was still captured for the record; svc-8 and svc-9 verified" "[ -s '$R/survey/wave-1-7d747e4d.log' ] && [ $(nev verify ok ".service==\"$G8\"") = 3 ] && [ $(nev verify ok ".service==\"$G9\"") = 2 ]"

echo "== H: a halt (STOP file) while a survey is pending -> the pending service is rolled back before apply exits"
newrun H; V9=$(vkof $G9)
LOGSFAKE_TOUCH="$R/STOP" CFFAKE_CRASH=$A9 bash "$M" apply --wave 1 --yes --survey --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "H1 STOP appeared at a-9's failure: exit 1, halted at the next boundary, svc-9 rolled back with 'the wave halts'; names back; a-49 never touched" "[ $rc = 1 ] && grep -q 'STOP file present' '$R/apply.log' && grep -q 'SURVEY svc-9 (2bd2f594): 1 of 2 bound apps in the plan failed -- the wave halts; rolling it back now' '$R/apply.log' && [ $(nev rollback fail ".app==\"$A9\"") = 1 ] && [ \"$(siname $G9)\" = svc-9 ] && [ $(nev bind-valkey ok ".app==\"$A49\"") = 0 ] && [ $(restarts $A49) = 0 ]"
check "H2 no wave-end line, lock released" "[ $(nev wave-end ok) = 0 ] && [ ! -e '$R/wave-1.lock' ]"
rm -f "$R/STOP"; bash "$M" apply --wave 1 --yes --run "$R" > "$R/apply2.log" 2>&1; rc=$?
check "H3 apply again after the halt (no crash): everything migrates; exit 0" "[ $rc = 0 ] && [ $(nev verify ok) = 8 ]"

echo "== B: surveyed failures do not trip the circuit breaker; the same crashes without --survey do"
newrun B
CFFAKE_CRASH=$A9,$A49,$A8,$A28 bash "$M" apply --wave 1 --yes --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "B0 (no --survey, the reference): 3 failures in a row -> circuit breaker, exit 1, a-7 and a-57 untouched" "[ $rc = 1 ] && grep -q 'circuit breaker' '$R/apply.log' && [ $(nev restart fail) -ge 3 ] && [ $(restarts $A7) = 0 ] && [ $(nev wave-end ok) = 0 ]"
newrun B2
CFFAKE_CRASH=$A9,$A49,$A8,$A28 bash "$M" apply --wave 1 --yes --survey --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "B1 (--survey): no breaker, exit 0, every app tried: svc-9 '2 of 2 bound apps in the plan failed', svc-8 '3 of 3' (cap 3, at once), svc-7 '1 of 3' (a-28; a-7 + a-57 verified then rolled back at the end)" "[ $rc = 0 ] && ! grep -q 'circuit breaker' '$R/apply.log' && grep -q 'SURVEY svc-9 (2bd2f594): 2 of 2 bound apps in the plan failed' '$R/apply.log' && grep -q 'SURVEY svc-8 (81b5df7b): 3 of 3 bound apps in the plan failed -- the cap of 3 failed apps is reached' '$R/apply.log' && grep -q 'SURVEY svc-7 (d3acf6c9): 1 of 3 bound apps in the plan failed -- the wave ends' '$R/apply.log' && [ $(nev verify ok ".service==\"$G7\"") = 2 ] && [ $(nev rollback ok ".service==\"$G7\"") = 2 ] && [ $(nev wave-end ok) = 1 ]"
check "B2 every service's names back; 4 log files" "[ \"$(siname $G7)\" = svc-7 ] && [ \"$(siname $G8)\" = svc-8 ] && [ \"$(siname $G9)\" = svc-9 ] && [ $(ls "$R/survey" | wc -l | tr -d ' ') = 4 ]"

echo "== N: the no-flag path is unchanged: a failure rolls the service back at once (case X shape)"
newrun N; V9=$(vkof $G9)
CFFAKE_CRASH=$A9 bash "$M" apply --wave 1 --yes --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "N1 a-9 fails -> svc-9 rolled back at once with today's cause; a-49 never bound to svc-9's valkey; no survey dir, no survey text; exit 0" "[ $rc = 0 ] && [ $(nev rollback fail ".app==\"$A9\" and (.note|startswith(\"cause: restart of a-9 failed: instances 0/1 after 2s; \"))") = 1 ] && [ $(nev bind-valkey ok ".app==\"$A49\" and .service==\"$G9\"") = 0 ] && [ ! -e '$R/survey' ] && ! grep -qE 'survey=on|SURVEY |survey:' '$R/apply.log' && [ $(nev verify ok ".service==\"$G8\"") = 3 ]"

echo "== V: a VERIFY failure (verify-hook.sh exits 1 for one app) is surveyed like a restart failure"
newrun V
printf '#!/usr/bin/env bash\n[ "$1" != "%s" ]\n' "$A9" > "$R/verify-hook.sh"   # the hook fails a-9 only
bash "$M" apply --wave 1 --yes --survey --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "V1 a-9: restart ok, verify fail 'verify-hook exit 1', entry '(verify, log ...)'; a-49 still verified on svc-9; svc-9 rolled back after it; a-9 restarted by the rollback (not crashing) -> rollback ok" "[ $rc = 0 ] && [ $(nev verify fail ".app==\"$A9\" and (.note|test(\"verify-hook exit 1\"))") = 1 ] && [ $(nev verify ok ".app==\"$A49\" and .service==\"$G9\"") = 1 ] && [ $(nev rollback ok ".app==\"$A9\" and (.note|startswith(\"cause: survey: 1 of 2 bound apps in the plan failed: a-9 (verify, log survey/wave-1-59e78dba.log (3 lines)); \")) and (.note|test(\"restart$\"))") = 1 ] && [ $(nev rollback ok ".service==\"$G9\"") = 2 ]"

echo "== T: the service's LAST app is a team-action one (no-binding): the deferred rollback still happens, at the wave's end"
newrun T
awk -F'\t' -v OFS='\t' 'NR>1 && $8=="a-57" {$12="no-binding:ups"} {print}' "$HERE/fixtures/waves-chain.tsv" > "$R/waves.tsv"
"$CF_CMD" seed "$R/waves.tsv" > /dev/null   # re-seed: a-57 has no binding now
bash "$M" provision --wave 1 --yes --run "$R" > "$R/prov.log" 2>&1; bash "$M" provision-check --wave 1 --run "$R" > "$R/pc.log" 2>&1
CFFAKE_CRASH=$A7 bash "$M" apply --wave 1 --yes --survey --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "T1 a-7 fails on svc-7, a-57 (last app) is SKIP team-action; svc-7 rolled back at the wave's end: '1 of 2 bound apps in the plan failed' (a-57 not counted); a-28 rolled back ok; a-57 has a team-action line and no rollback line" "[ $rc = 0 ] && [ $(nev team-action ok ".app==\"$A57\"") = 1 ] && grep -q 'SURVEY svc-7 (d3acf6c9): 1 of 2 bound apps in the plan failed -- the wave ends' '$R/apply.log' && [ $(nev rollback ok ".app==\"$A28\" and .service==\"$G7\" and (.note|startswith(\"cause: survey: 1 of 2 bound apps in the plan failed: a-7 (restart\"))") = 1 ] && [ $(nev rollback ok ".app==\"$A57\"") = 0 ] && [ $(nev rollback fail ".app==\"$A57\"") = 0 ] && [ \"$(siname $G7)\" = svc-7 ]"

echo "== X: a pending survey superseded by a BIND failure of a sibling -> today's immediate rollback wins, the survey forgets the service and says so"
newrun X
CFFAKE_BIND_FAIL=$A49 CFFAKE_CRASH=$A9 bash "$M" apply --wave 1 --yes --survey --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "X1 a-9 surveyed, then a-49's bind to svc-9's valkey fails -> svc-9 rolled back with the bind cause (no survey cause); the survey prints the forgotten entry; wave goes on, exit 0" "[ $rc = 0 ] && [ $(nev restart fail ".app==\"$A9\"") = 1 ] && [ $(nev rollback fail ".app==\"$A9\" and .service==\"$G9\" and (.note|startswith(\"cause: bind-valkey of a-49 failed: \"))") = 1 ] && [ $(ledger "select(.step==\"rollback\" and .service==\"$G9\" and (.note|test(\"survey:\"))) | .app" | wc -l | tr -d ' ') = 0 ] && grep -q 'survey: svc-9 was rolled back by a bind/unbind failure -- its surveyed apps: a-9 (restart, log survey/wave-1-59e78dba.log (3 lines))' '$R/apply.log' && [ $(nev verify ok ".service==\"$G7\"") = 3 ] && [ $(nev wave-end ok) = 1 ]"

echo "== K: a DATASTORE service's failure under --survey still counts toward the circuit breaker (review 2026-12-06, finding 2)"
newrun K
awk -F'\t' -v OFS='\t' 'NR>1 && $3=="svc-7" {$12="datastore"} {print}' "$HERE/fixtures/waves-chain.tsv" > "$R/waves.tsv"
printf '#!/usr/bin/env bash\nexit 0\n' > "$R/copy-data.sh"
BREAKER=1 CFFAKE_CRASH=$A7 bash "$M" apply --wave 1 --yes --survey --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "K1 BREAKER=1 + datastore svc-7 + --survey: a-7 fails -> rolled back at once AND the wave stops (exit 1, 'circuit breaker', no wave-end); a-57 untouched" "[ $rc = 1 ] && grep -q 'not surveyed, rolled back now' '$R/apply.log' && grep -q 'circuit breaker' '$R/apply.log' && [ $(nev wave-end ok) = 0 ] && [ $(restarts $A57) = 0 ] && [ \"$(siname $G7)\" = svc-7 ]"
newrun K2
awk -F'\t' -v OFS='\t' 'NR>1 && $3=="svc-7" {$12="datastore"} {print}' "$HERE/fixtures/waves-chain.tsv" > "$R/waves.tsv"
printf '#!/usr/bin/env bash\nexit 0\n' > "$R/copy-data.sh"
BREAKER=1 CFFAKE_CRASH=$A7 bash "$M" apply --wave 1 --yes --run "$R" > "$R/apply.log" 2>&1; rc=$?
check "K2 the same without --survey (the reference): exit 1, circuit breaker, no wave-end" "[ $rc = 1 ] && grep -q 'circuit breaker' '$R/apply.log' && [ $(nev wave-end ok) = 0 ]"

echo "== R: the options are refused where they do not apply, before anything happens"
newrun R; n=$(grep -c . "$R/ledger.jsonl")
bash "$M" status --wave 1 --survey --run "$R" > "$R/r1.log" 2>&1; rc1=$?
bash "$M" apply --wave 1 --yes --survey-max 2 --run "$R" > "$R/r2.log" 2>&1; rc2=$?
bash "$M" apply --wave 1 --yes --survey --survey-max 0 --run "$R" > "$R/r3.log" 2>&1; rc3=$?
bash "$M" apply --wave 1 --yes --survey --survey-max=x --run "$R" > "$R/r4.log" 2>&1; rc4=$?
check "R1 --survey on status: refused" "[ $rc1 = 1 ] && grep -q 'are apply options (got: status)' '$R/r1.log'"
check "R2 --survey-max without --survey: refused" "[ $rc2 = 1 ] && grep -q 'survey-max needs --survey' '$R/r2.log'"
check "R3 --survey-max 0 and --survey-max=x: refused; nothing in the ledger, no lock" "[ $rc3 = 1 ] && [ $rc4 = 1 ] && grep -q 'a whole number above 0' '$R/r3.log' && grep -q 'a whole number above 0' '$R/r4.log' && [ $(grep -c . "$R/ledger.jsonl") = $n ] && [ ! -e '$R/wave-1.lock' ]"

echo; echo "$fails FAIL(s)  (workdir $W)"; [ "$fails" = 0 ]
