#!/usr/bin/env bash
# case-done.sh -- offline cases for `plan --done <old run>` (a second phase on top of a half-finished one) and
# `plan --spaces <file>` (only the listed spaces). Usage: bash migrate/test/case-done.sh [workdir]
# Part D builds a real "previous phase" against cf-fake from migrate/example/waves.tsv (12 services, 2 waves):
#   wave 1 applied (4 cut over), cache-16 rolled back, cache-22 confirmed + retired; wave 2 staged only.
# Then a second-phase report is written as the real merge would show it (standbys have no consumer rows,
# the retired one is gone, one standby still has an EXTERNAL consumer, one standby is unknown, one service
# is brand new) and planned with --done into a new run dir; status / guards / provision-check / apply follow.
# Part S uses test/fixtures/merged_report.csv (sim/dev + oaisys/dev) without the fake.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; M="$HERE/../migrate.sh"; W="${1:-$(mktemp -d)}"; mkdir -p "$W"
export CF_CMD="$HERE/cf-fake" BOSH_CMD="$HERE/bosh-fake" JOB_POLL=0 SOAK=0 MIGRATE_OP=test RESTART_TIMEOUT=2
fails=0; pass(){ echo "PASS  $1"; }; fail(){ echo "FAIL  $1"; fails=$((fails+1)); }
check(){ if eval "$2"; then pass "$1"; else fail "$1 -- [$2]"; fi; }
col(){ awk -F'\t' -v c="$2" -v v="$3" -v p="$4" 'NR>1 && $c==v {print $p}' "$1" | sort -u; }   # col <tsv> <col> <value> <print col>
held(){ awk -F'\t' -v r="$2" 'NR>1 && $13==r && !s[$4]++' "$1/held-back.tsv" | wc -l | tr -d ' '; }   # held <run> <reason> -> distinct services
heldrows(){ awk -F'\t' -v r="$2" 'NR>1 && $13==r' "$1/held-back.tsv" | wc -l | tr -d ' '; }
G0=2f6fe3d9-1e8a-48cf-ae53-4d6e0f5ca70a; G16=372a9867-d67f-41d4-82f8-74d134137944; G22=f4b2043b-d0ba-4014-bbfc-bb7c118ef75a; G24=aec25510-e3df-482b-8f10-d96287c8fbd0

echo "== D: the previous phase (real run against the fake)"
OLD="$W/old"; rm -rf "$OLD"; mkdir -p "$OLD"; cp "$HERE/../example/waves.tsv" "$OLD/"
export CFFAKE_STATE="$OLD/cf.json" SAFEFAKE_STATE="$OLD/safe"; "$CF_CMD" seed "$OLD/waves.tsv" > /dev/null
printf 'SAFE_RUN="%s"\n' "$HERE/safe-fake" > "$OLD/vault.conf"
# wave 1: three services staged ahead, cache-24 left for a DAY-OF create inside apply (no rename-valkey line for it -- review 2026-12-02, 1)
bash "$M" provision --wave 1 --service cache-0 --yes --run "$OLD" > "$OLD/prov.log" 2>&1 && bash "$M" provision --wave 1 --service cache-16 --yes --run "$OLD" >> "$OLD/prov.log" 2>&1 \
  && bash "$M" provision --wave 1 --service cache-22 --yes --run "$OLD" >> "$OLD/prov.log" 2>&1 && bash "$M" provision --wave 2 --yes --run "$OLD" >> "$OLD/prov.log" 2>&1 \
  && { bash "$M" provision-check --run "$OLD" > "$OLD/pc.log" 2>&1; true; } \
  && bash "$M" apply --wave 1 --yes --run "$OLD" > "$OLD/apply.log" 2>&1 \
  && bash "$M" rollback --wave 1 --service cache-16 --yes --reason "team asked" --run "$OLD" > "$OLD/rb.log" 2>&1 \
  && bash "$M" confirm --wave 1 --service cache-22 --by team --yes --run "$OLD" > "$OLD/conf.log" 2>&1 \
  && bash "$M" retire --wave 1 --service cache-22 --force --no-census --yes --run "$OLD" > "$OLD/ret.log" 2>&1
rc=$?; rv24=$(jq -c --arg s $G24 'select(.service==$s and .step=="rename-valkey")' "$OLD/ledger.jsonl" | wc -l | tr -d ' ')
check "D0 previous phase built: 4 cut over (cache-24 created day-of, no rename-valkey line), cache-16 rolled back, cache-22 retired, 8 staged" "[ $rc = 0 ] && bash '$M' status --run '$OLD' | grep -q '^TOTAL *12 *12 *0 *0 *1 | *12 *3 ' && [ $rv24 = 0 ]"

# the second-phase report, as merge would write it now
REP="$W/report2.csv"; NEWG=00000099-0000-4000-8000-000000000999; UNKG=00000098-0000-4000-8000-000000000998
{ echo "app_name,space,org,app_guid,method,static_ref,static_ref_target,redis_service_name,redis_service_space,redis_service_org,redis_deployment,service_instance_guid,platform,deployment_exists,live_connection,source"
  # cache-16 (rolled back: base name again) and the 8 wave-2 services (never touched in CF: base name), with their apps
  awk -F'\t' 'NR>1 && ($4=="'$G16'" || $1==2) {printf "%s,%s,%s,%s,cf-bind,,,%s,%s,%s,redis-%s-%s,%s,linux,yes,yes,both\n", $8,$11,$10,$9,$3,$6,$5,$7,$4,$4}' "$OLD/waves.tsv"
  echo "EXTERNAL(10.0.0.9),,,,external,,,cache-0-redis-standby,dev,acme,redis-cache-small-$G0,$G0,linux,yes,yes,backward"     # a finished service's standby still used
  echo "stray-app,dev,acme,00000097-0000-4000-8000-000000000997,cf-bind,,,zzz-redis-standby,dev,acme,redis-cache-small-$UNKG,$UNKG,linux,yes,no,forward"   # a standby the record does not know
  echo "new-app,dev,acme,00000096-0000-4000-8000-000000000996,cf-bind,,,cache-new,dev,acme,redis-cache-small-$NEWG,$NEWG,linux,yes,yes,both"
  VK0=$(jq -r --arg s $G0 'select(.service==$s and .step=="create-valkey" and .outcome=="ok") | .note' "$OLD/ledger.jsonl" | grep -oE '[0-9a-f-]{36}' | head -1)
  echo "app-0,dev,acme,860c4212-e028-4013-ba36-4cab96e5aa45,cf-bind,,,cache-0,dev,acme,valkey-cache-small-$VK0,$VK0,linux,yes,yes,both"; } > "$REP"   # the migrated app on its Valkey (RCD_INCLUDE_VALKEY scan): never a Redis to plan

NEW="$W/new"; rm -rf "$NEW"; mkdir -p "$NEW"; cp "$OLD/vault.conf" "$NEW/"
bash "$M" plan "$REP" --run "$NEW" --done "$OLD" --wave-size 4 > "$NEW/plan.log" 2>&1; rc=$?
check "D1 plan --done exits 0, writes waves.tsv, ledger.jsonl, phase1-check.tsv" "[ $rc = 0 ] && [ -s '$NEW/waves.tsv' ] && [ -s '$NEW/ledger.jsonl' ] && [ -s '$NEW/phase1-check.tsv' ]"
w0svc=$(col "$NEW/waves.tsv" 1 0 3 | paste -sd, -); w0rows=$(awk -F'\t' '$1==0' "$NEW/waves.tsv" | wc -l | tr -d ' '); w0noflag=$(awk -F'\t' '$1==0 && $12 !~ /(^|,)phase1(,|$)/' "$NEW/waves.tsv" | wc -l | tr -d ' ')
check "D2 wave 0 = the 3 finished services (cache-0, cache-22, cache-24), their old rows, flag phase1" "[ '$w0svc' = cache-0,cache-22,cache-24 ] && [ $w0rows = 3 ] && [ $w0noflag = 0 ]"
W16=$(col "$NEW/waves.tsv" 4 $G16 1)
nopen=$(awk -F'\t' 'NR>1 && $12 ~ /phase1-open/ && !s[$4]++' "$NEW/waves.tsv" | wc -l | tr -d ' '); newfl=$(col "$NEW/waves.tsv" 4 $NEWG 12)
check "D3 cache-16 and the 8 staged services are planned again with flag phase1-open; cache-new has no such flag" "[ -n '$W16' ] && [ '$W16' != 0 ] && [ $nopen = 9 ] && [ -z '$newfl' ]"
l0=$(jq -c 'select(.wave==0)' "$NEW/ledger.jsonl" | wc -l | tr -d ' '); lold3=$(jq -c --arg a $G0 --arg b $G22 --arg c $G24 'select(.service==$a or .service==$b or .service==$c)' "$OLD/ledger.jsonl" | wc -l | tr -d ' ')
l16bad=$(jq -c --arg s $G16 --argjson w "$W16" 'select(.service==$s and .wave!=$w)' "$NEW/ledger.jsonl" | wc -l | tr -d ' '); l16new=$(jq -c --arg s $G16 'select(.service==$s)' "$NEW/ledger.jsonl" | wc -l | tr -d ' '); l16old=$(jq -c --arg s $G16 'select(.service==$s)' "$OLD/ledger.jsonl" | wc -l | tr -d ' ')
nosrc=$(jq -c 'select(.src==null)' "$NEW/ledger.jsonl" | wc -l | tr -d ' ')
check "D4 the ledger holds the 3 finished services' lines as wave 0 ($l0) and cache-16's $l16old lines under its new wave $W16, each with src" "[ $l0 = $lold3 ] && [ $l0 -gt 0 ] && [ $l16bad = 0 ] && [ $l16new = $l16old ] && [ $nosrc = 0 ]"
check "D5 phase1-check.tsv: 1 standby-still-used (cache-0, EXTERNAL), 1 standby-not-in-record (zzz), 0 open-not-replanned" \
  "[ $(grep -c '^standby-still-used' $NEW/phase1-check.tsv) = 1 ] && grep -q '^standby-still-used.cache-0-redis-standby' $NEW/phase1-check.tsv && [ $(grep -c '^standby-not-in-record' $NEW/phase1-check.tsv) = 1 ] && [ $(grep -c '^open-not-replanned' $NEW/phase1-check.tsv) = 0 ]"
check "D6 summary: Previous phase section with the counts; stdout line" \
  "grep -q '^| migrated before, carried as wave 0 (flag phase1) | 3 services, 3 apps, 3 connections |$' $NEW/plan-summary.md && grep -q '^| of which confirmed / retired | 1 / 1 |$' $NEW/plan-summary.md && grep -q '^| touched before but not finished, planned again (flag phase1-open) | 9 services |$' $NEW/plan-summary.md && grep -q '^| touched before, NOT planned again .* | 0 services (0 with rows) |$' $NEW/plan-summary.md && grep -q '^| rows on a Valkey deployment .* | 1 |$' $NEW/plan-summary.md && grep -q '^plan: --done .*: 3 service(s) / 3 app(s) / 3 connection(s) migrated before -> wave 0 (1 confirmed, 1 retired); 9 open service(s) planned again' $NEW/plan.log"
live0=$(awk -F'\t' 'NR>1 && $1!=0 && $3=="cache-0"' "$NEW/waves.tsv" | wc -l | tr -d ' ')
check "D7 no zzz/cache-0 standby row and no Valkey-deployment row in waves.tsv; cache-new planned; summary services count = 10 (9 + new)" \
  "! grep -q 'redis-standby' $NEW/waves.tsv && ! grep -q 'valkey-cache-small' $NEW/waves.tsv && [ $live0 = 0 ] && [ -n \"$(col $NEW/waves.tsv 4 $NEWG 1)\" ] && grep -q '^| services | 10 |$' $NEW/plan-summary.md"
bash "$M" status --run "$NEW" > "$NEW/status.log" 2>&1
check "D8 status: wave 0 row 3 services / 3 connections all verified, 1 retired; TOTAL 13 services, 3 verified" \
  "grep -qE '^0 +3 +3 +0 +0 +1 \| +3 +3 100% +3 100% ' $NEW/status.log && grep -qE '^TOTAL +13 +12 +0 +0 +1 \| +13 +3 ' $NEW/status.log"
order=$(awk 'NR>1 && $1 ~ /^[0-9]+$/ {print $1}' "$NEW/status.log" | paste -sd, -); sorder=$(awk -F'\t' 'NR>1 {print $1}' "$NEW/status/summary.tsv" | grep -E '^[0-9]+$' | paste -sd, -)
sorted=$(printf '%s' "$order" | tr ',' '\n' | sort -n | paste -sd, -); lastw=$(awk -F'\t' 'NR>1 {print $1}' "$NEW/waves.tsv" | tail -1)
check "D8b status rows are in wave order ($order), wave 0 first, on screen and in status/summary.tsv, although the plan lists wave 0 last" "[ '$order' = '$sorted' ] && [ '$sorder' = '$sorted' ] && [ '${order%%,*}' = 0 ] && [ '$lastw' = 0 ]"
bash "$M" status --wave 0 --run "$NEW" > "$NEW/status0.log" 2>&1; rc=$?
check "D9 status --wave 0 works and names the three" "[ $rc = 0 ] && grep -q cache-0 $NEW/status0.log && grep -q cache-24 $NEW/status0.log"
bash "$M" status --wave "$W16" --run "$NEW" > "$NEW/status16.log" 2>&1
check "D10 status --wave $W16: cache-16 shows ROLLED-BACK (its history came along)" "grep -q 'cache-16' $NEW/status16.log && grep -qi 'ROLLED-BACK' $NEW/status16.log"
for c in "apply --wave 0" "provision --waves 0-1" "preflight --wave 0" "dry-run --wave 0"; do
  bash "$M" $c --yes --run "$NEW" > "$NEW/guard.log" 2>&1; rc=$?
  nosrc=$(jq -c 'select(.src==null)' "$NEW/ledger.jsonl" | wc -l | tr -d ' ')
  check "D11 '$c' refused (wave 0 is the record), exit 1, nothing new in the ledger" "[ $rc = 1 ] && grep -q 'wave 0 holds the previous phase' $NEW/guard.log && [ $nosrc = 0 ]"
done
bash "$M" provision-check --run "$NEW" > "$NEW/pc.log" 2>&1; rc=$?
# cache-new is not in the fake's world (its GET answers an error document), so it counts as the one api-error, not MISSING
check "D12 provision-check over every wave: cache-22 RETIRED (not checked, outside the denominator), 11 of 12 ok, FAIL with the retired note" \
  "[ $rc = 1 ] && grep -q '^RETIRED  wave 0 *cache-22' $NEW/pc.log && grep -q '^PROVISION-CHECK: FAIL (11 of 12 ok, 0 missing, 0 mismatched, 0 hollow, 1 api-errors; .*; 1 retired, not checked)$' $NEW/pc.log && [ $(grep -c '^OK .*cache-0 \|^OK .*cache-24 ' $NEW/pc.log) = 2 ]"
ok0=$(awk -F'\t' 'NR>1 && $1==0 && $11=="OK"' "$NEW/provision-check.tsv" | wc -l | tr -d ' '); okn=$(awk -F'\t' 'NR>1 && $1!=0 && $11=="OK"' "$NEW/provision-check.tsv" | wc -l | tr -d ' ')
check "D13 the two cut-over services are OK in wave 0 and the 9 staged ones OK in theirs" "[ $ok0 = 2 ] && [ $okn = 9 ]"
echo "== D14: the re-planned wave runs: provision creates cache-new's valkey, apply redoes cache-16 after its rollback"
bash "$M" provision --wave "$W16" --yes --run "$NEW" > "$NEW/prov16.log" 2>&1 && bash "$M" provision-check --wave "$W16" --run "$NEW" > "$NEW/pc16.log" 2>&1 \
  && bash "$M" apply --wave "$W16" --service cache-16 --yes --run "$NEW" > "$NEW/apply16.log" 2>&1; rc=$?   # cache-new is unknown to the fake
newcreate16=$(jq -c --arg s $G16 'select(.service==$s and .step=="create-valkey" and .outcome=="ok" and .src==null)' "$NEW/ledger.jsonl" | wc -l | tr -d ' ')
check "D14 apply wave $W16 exits 0; cache-16 VERIFIED again, its old staged valkey adopted (no new create for it)" \
  "[ $rc = 0 ] && bash '$M' status --wave $W16 --run '$NEW' | grep -q 'cache-16.*VERIFIED' && [ $newcreate16 = 0 ]"
echo "== D15-18: refusals"
bash "$M" plan "$REP" --run "$NEW" --done "$OLD" > "$NEW/plan2.log" 2>&1; rc=$?
l0b=$(jq -c 'select(.wave==0)' "$NEW/ledger.jsonl" | wc -l | tr -d ' ')
check "D15 a second plan --done into the same run dir is refused (ledger exists), ledger untouched" "[ $rc = 1 ] && grep -q 'imported once' $NEW/plan2.log && [ $l0b = $l0 ]"
bash "$M" plan "$REP" --run "$OLD" --done "$OLD" > "$W/plan3.log" 2>&1; rc=$?
check "D16 --done into the old run dir itself is refused" "[ $rc = 1 ] && grep -q 'must differ' $W/plan3.log"
bash "$M" status --run "$NEW" --done "$OLD" > "$W/plan4.log" 2>&1; rc=$?
check "D17 --done on another subcommand is refused" "[ $rc = 1 ] && grep -q 'plan options' $W/plan4.log"
X="$W/x"; rm -rf "$X"; mkdir -p "$X"; echo '{"ts":"t","wave":1,"service":"s","app":"","step":"wave-start","outcome":"ok","ms":0,"op":"x","note":""}' > "$X/ledger.jsonl"
bash "$M" plan "$REP" --run "$X" > "$X/plan.log" 2>&1; rc=$?
check "D18 plan without --done into a dir with a ledger: planned, with the note, and the standby-row hint" "[ $rc = 0 ] && grep -q 'wave numbers belong to the previous plan' $X/plan.log && grep -q 'name a \*-redis-standby service' $X/plan.log"
cp "$NEW/waves.tsv" "$W/waves.keep"; bash "$M" plan "$REP" --run "$NEW" > "$W/plan5.log" 2>&1; rc=$?
check "D19 a plain plan over an imported record is refused, waves.tsv untouched" "[ $rc = 1 ] && grep -q 'holds an imported record' $W/plan5.log && cmp -s $NEW/waves.tsv $W/waves.keep"
for wv in 00 +0 0.0 1x; do bash "$M" apply --wave $wv --yes --run "$NEW" > "$W/wv.log" 2>&1; rc=$?
  check "D20 --wave '$wv' is refused by the parser (one form for a wave number)" "[ $rc = 1 ] && grep -q 'whole number' $W/wv.log"; done
bash "$M" provision --waves 0-1x --yes --run "$NEW" > "$W/wv.log" 2>&1; rc=$?
check "D20b --waves '0-1x' refused" "[ $rc = 1 ] && grep -q 'A-B with whole numbers' $W/wv.log"
bash "$M" name-check --run "$NEW" > "$NEW/nc.log" 2>&1; rc=$?
nc22=$(jq -c --arg s $G22 'select(.service==$s and .step=="name-check" and .src==null)' "$NEW/ledger.jsonl" | wc -l | tr -d ' ')
check "D21 name-check over every wave: cache-22 RETIRED, not checked, no name-check fail recorded for it; the others answered" \
  "grep -q 'cache-22: RETIRED' $NEW/nc.log && [ $nc22 = 0 ] && grep -q 'cache-0: in sync' $NEW/nc.log"
bash "$M" rollback --wave 0 --service cache-24 --yes --reason "team asked, 40 days later" --run "$NEW" > "$NEW/rb0.log" 2>&1; rc=$?
check "D22 rollback --wave 0 works on a finished service and points at the next plan --done, not at apply --wave 0" \
  "[ $rc = 0 ] && grep -q 'plan --done' $NEW/rb0.log && ! grep -q 'apply --wave 0' $NEW/rb0.log && bash '$M' status --wave 0 --run '$NEW' | grep -q 'cache-24.*ROLLED-BACK'"

echo "== S: --spaces on the fixture report (sim/dev, oaisys/dev)"
F="$HERE/fixtures/merged_report.csv"; G="$HERE/fixtures/plan-golden"
splan(){ local r="$W/$1"; shift; rm -rf "$r"; mkdir -p "$r"; bash "$M" plan "${SREP:-$F}" --run "$r" "$@" > "$r/plan.log" 2>&1; echo $? > "$r/rc"; }
printf 'dev\n' > "$W/sp-dev.txt"; splan s1 --spaces "$W/sp-dev.txt"
check "S1 'dev' (both orgs): every component in scope -> waves.tsv identical to the golden default plan; Scope section says 0 held" \
  "[ $(cat $W/s1/rc) = 0 ] && cmp -s $W/s1/waves.tsv $G/waves.tsv && grep -q '^| held back: shared with an unlisted space .* | 0 | 0 | 0 |$' $W/s1/plan-summary.md && [ $(grep -c . $W/s1/held-back.tsv) = 1 ]"
printf '# only the sim org\r\nsim/dev, nowhere\r\n' > "$W/sp-sim.txt"; splan s2 --spaces "$W/sp-sim.txt"
check "S2 'sim/dev' (CRLF, comment, comma): the two oaisys components are out of scope, none shared; token 'nowhere' reported" \
  "[ $(cat $W/s2/rc) = 0 ] && ! grep -q 'serviceshealthcheck-redis\|redis-small-test' $W/s2/waves.tsv && [ $(held $W/s2 outside) = 2 ] && grep -q '^| out of scope: every member in an unlisted space | 2 | 2 | 2 |$' $W/s2/plan-summary.md && grep -q '^plan: --spaces: 2 token(s) (1 matched, 1 matched nothing: nowhere)' $W/s2/plan.log"
check "S2b planned counts exclude the held members (services 4 of 6, apps 9 of 11) and the IP line follows" "grep -q '^| services | 4 |$' $W/s2/plan-summary.md && grep -q '^| apps | 9 |$' $W/s2/plan-summary.md && grep -q '^IP headroom needed: 4 Valkeys' $W/s2/plan-summary.md"
SREP="$W/shared.csv"; cp "$F" "$SREP"
echo "qa-app,qa,other,0000001c-0000-4000-8000-000000000028,cf-bind,,,sim-redis-cache,dev,sim,redis-cache-small-00000065-0000-4000-8000-000000000101,00000065-0000-4000-8000-000000000101,linux,yes,yes,both" >> "$SREP"
splan s3 --spaces "$W/sp-sim.txt"; unset SREP
check "S3 an app in other/qa bound to sim-redis-cache: the cache component is held back as 'shared' (6 apps), not split, not planned" \
  "[ $(cat $W/s3/rc) = 0 ] && ! grep -q 'sim-redis-cache' $W/s3/waves.tsv && [ $(heldrows $W/s3 shared) = 6 ] && grep -q '^| held back: shared with an unlisted space .* | 1 | 1 | 6 |$' $W/s3/plan-summary.md && grep -q '^| services | 3 |$' $W/s3/plan-summary.md"
check "S3b stdout names the held counts and the file" "grep -q '^plan: --spaces: .*held back 1 component(s) / 1 service(s) / 6 app(s) shared with unlisted spaces; 2 / 2 / 2 out of scope -> .*/held-back.tsv$' $W/s3/plan.log"
printf 'a/b/c\n' > "$W/sp-bad.txt"; splan s4 --spaces "$W/sp-bad.txt"
check "S4 a token with two slashes is refused, nothing written" "[ $(cat $W/s4/rc) = 1 ] && grep -q 'two slashes' $W/s4/plan.log && [ ! -e $W/s4/waves.tsv ]"
printf '# nothing here\n\n' > "$W/sp-empty.txt"; splan s5 --spaces "$W/sp-empty.txt"
check "S5 a comments-only list is refused, nothing written" "[ $(cat $W/s5/rc) = 1 ] && grep -q 'has no space names' $W/s5/plan.log && [ ! -e $W/s5/waves.tsv ]"
splan s6 --spaces "$W/does-not-exist.txt"
check "S6 a missing list file is refused" "[ $(cat $W/s6/rc) = 1 ] && grep -q 'missing or empty' $W/s6/plan.log"
bash "$M" status --run "$W/s1" --spaces "$W/sp-dev.txt" > "$W/s7.log" 2>&1; rc=$?
check "S7 --spaces on another subcommand is refused" "[ $rc = 1 ] && grep -q 'plan options' $W/s7.log"
echo "== S8: pattern tokens ~ERE (any org, case-insensitive, contains) and org/~ERE"
SREP="$W/pattern.csv"; cp "$F" "$SREP"
for x in "svc-a:Dev-Team:sim:a1:00000071" "svc-b:PRODdev:other:b1:00000072" "svc-c:qa:other:c1:00000073"; do IFS=: read -r sv sp og ap gg <<< "$x"
  echo "app-$ap,$sp,$og,0000$ap-0000-4000-8000-0000000000$ap,cf-bind,,,$sv,$sp,$og,redis-cache-small-$gg-0000-4000-8000-000000000$gg,$gg-0000-4000-8000-000000000$gg,linux,yes,yes,both" >> "$SREP"; done
printf '~dev\n' > "$W/sp-re.txt"; splan s8 --spaces "$W/sp-re.txt"
check "S8a '~dev': Dev-Team and PRODdev are in (any case, any position), qa is out, the fixture's dev spaces in; 1 token matched" \
  "[ $(cat $W/s8/rc) = 0 ] && grep -q 'svc-a' $W/s8/waves.tsv && grep -q 'svc-b' $W/s8/waves.tsv && ! grep -q 'svc-c' $W/s8/waves.tsv && [ $(held $W/s8 outside) = 1 ] && grep -q '^| services | 8 |$' $W/s8/plan-summary.md && grep -q '^plan: --spaces: 1 token(s) (1 matched, 0 matched nothing)' $W/s8/plan.log"
printf 'sim/~dev, ~zzz\n' > "$W/sp-ore.txt"; splan s9 --spaces "$W/sp-ore.txt"
check "S9 'sim/~dev': only the sim org's dev-named spaces are in (svc-a + sim/dev), PRODdev of org other and oaisys/dev out; '~zzz' reported as matching nothing" \
  "[ $(cat $W/s9/rc) = 0 ] && grep -q 'svc-a' $W/s9/waves.tsv && ! grep -q 'svc-b' $W/s9/waves.tsv && ! grep -q 'serviceshealthcheck-redis' $W/s9/waves.tsv && [ $(held $W/s9 outside) = 4 ] && grep -q 'matched nothing: ~zzz)' $W/s9/plan.log"
printf '~[\n' > "$W/sp-badre.txt"; splan s10 --spaces "$W/sp-badre.txt"
check "S10 an invalid pattern is refused, nothing written" "[ $(cat $W/s10/rc) = 1 ] && grep -q 'not a valid pattern' $W/s10/plan.log && [ ! -e $W/s10/waves.tsv ]"
printf 'other/~\n' > "$W/sp-emptyre.txt"; splan s11 --spaces "$W/sp-emptyre.txt"
check "S11 an empty pattern is refused" "[ $(cat $W/s11/rc) = 1 ] && grep -q 'no pattern after' $W/s11/plan.log"
unset SREP

echo "== DS: --done and --spaces together: wave 0 rows carry scope:in / scope:out"
NEW2="$W/new2"; rm -rf "$NEW2"; mkdir -p "$NEW2"; printf 'acme/dev\n' > "$W/sp-acme.txt"
bash "$M" plan "$REP" --run "$NEW2" --done "$OLD" --spaces "$W/sp-acme.txt" > "$NEW2/plan.log" 2>&1; rc=$?
notin=$(awk -F'\t' '$1==0 && $12 !~ /scope:in/' "$NEW2/waves.tsv" | wc -l | tr -d ' '); w0b=$(awk -F'\t' '$1==0' "$NEW2/waves.tsv" | wc -l | tr -d ' ')
check "DS1 every wave 0 row ($w0b) is scope:in (all of acme/dev); summary says 3 services in the listed spaces" "[ $rc = 0 ] && [ $w0b = 3 ] && [ $notin = 0 ] && grep -q '^| of which in the listed spaces (flag scope:in) | 3 services, 3 apps |$' $NEW2/plan-summary.md"
NEW3="$W/new3"; rm -rf "$NEW3"; mkdir -p "$NEW3"; printf 'other/nowhere\n' > "$W/sp-none.txt"
bash "$M" plan "$REP" --run "$NEW3" --done "$OLD" --spaces "$W/sp-none.txt" > "$NEW3/plan.log" 2>&1; rc=$?
notout=$(awk -F'\t' '$1==0 && $12 !~ /scope:out/' "$NEW3/waves.tsv" | wc -l | tr -d ' '); w0c=$(awk -F'\t' '$1==0' "$NEW3/waves.tsv" | wc -l | tr -d ' ')
nopen0=$(awk -F'\t' '$1==0 && $12 ~ /phase1-open/ && !s[$4]++' "$NEW3/waves.tsv" | wc -l | tr -d ' '); l16c=$(jq -c --arg s $G16 'select(.service==$s and .wave==0)' "$NEW3/ledger.jsonl" | wc -l | tr -d ' ')
check "DS2 a list matching nothing: 3 done + 9 open services all carried in wave 0 (scope:out), the open ones flagged phase1-open with their lines, reasons held-back:outside" \
  "[ $rc = 0 ] && [ $w0c = 12 ] && [ $notout = 0 ] && [ $nopen0 = 9 ] && [ $l16c = $l16old ] && [ $(grep -c '^open-not-replanned.*held-back:outside' $NEW3/phase1-check.tsv) = 9 ] && grep -q '^| touched before, NOT planned again .* | 9 services (9 with rows) |$' $NEW3/plan-summary.md && [ $(jq -c 'select(.wave!=0)' $NEW3/ledger.jsonl | wc -l | tr -d ' ') = 0 ]"
NEW4="$W/new4"; rm -rf "$NEW4"; mkdir -p "$NEW4"
bash "$M" plan "$REP" --run "$NEW4" --done "$NEW3" --spaces "$W/sp-acme.txt" > "$NEW4/plan.log" 2>&1; rc=$?
nopen4=$(awk -F'\t' 'NR>1 && $1!=0 && $12 ~ /phase1-open/ && !s[$4]++' "$NEW4/waves.tsv" | wc -l | tr -d ' '); dupfl=$(awk -F'\t' '$12 ~ /phase1.*phase1|scope:.*scope:/' "$NEW4/waves.tsv" | wc -l | tr -d ' ')
check "DS3 a third phase on top of the second (--done \$NEW3): the 9 carried-open services are planned again from their wave 0 record, the 3 done stay wave 0, no flag repeated" \
  "[ $rc = 0 ] && [ $nopen4 = 9 ] && [ \"$(col $NEW4/waves.tsv 1 0 3 | paste -sd, -)\" = cache-0,cache-22,cache-24 ] && [ $dupfl = 0 ]"

echo; echo "case-done: $fails failure(s)"; [ "$fails" = 0 ]
