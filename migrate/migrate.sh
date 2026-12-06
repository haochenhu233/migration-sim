#!/usr/bin/env bash
# migrate.sh -- Redis->Valkey migration tool (operator layer). See DESIGN.md.
#     migrate.sh status [--wave N] [--run <dir>]      (dashboard; wrap in: watch -n 3 -c ...)
# Run dir holds waves.tsv (the plan) + ledger.jsonl (what happened) + commands.log + lock + STOP,
#   inventory.tsv (names/guids/state per app-Redis-Valkey line, for the client's review),
#   vault.conf (optional: SAFE_RUN=... for name-sync / name-check), name-sync-wave-N.sh (the safe commands, always),
#   bosh.conf (BOSH_CMD=... for provision-check's BOSH half, e.g. "genesis @sbx-us b"; or export BOSH_CMD),
#   survey/ (apply --survey: the recent log of every app that failed on its Valkey, wave-N-<app guid8>.log).
set -uo pipefail
SUB="${1:-}"; shift || true
RUN="."; WAVE=""
WSIZE=""; MAXAPPS=""; SILENTMAX=""; ORDER=""; FREE_IPS=""; SVCRE=""; ARG=""; WAVES=""; SVCF=""; YES=""; FORCE=""; NO_ROLLING=""; FIX=""; ISOLATE=""; MAXINFLIGHT=""
APPF=""; REASON=""; BY=""; GRACE="336h"; NO_CENSUS=""; SPACES_FILE=""; DONE_RUN=""; SURVEY=""; SURVEY_MAX=""
while [ "${1:-}" ]; do case "$1" in --spaces) SPACES_FILE="$2"; shift 2;; --done) DONE_RUN="$2"; shift 2;; --run) RUN="$2"; shift 2;; --wave) WAVE="$2"; shift 2;; --waves) WAVES="$2"; shift 2;; --service) SVCF="$2"; shift 2;; --yes) YES=1; shift;; --force) FORCE=1; shift;; --fix) FIX=1; shift;; --no-rolling) NO_ROLLING=1; shift;; --no-bosh) NO_BOSH=1; shift;; --app) APPF="$2"; shift 2;; --reason) REASON="$2"; shift 2;; --by) BY="$2"; shift 2;; --grace) GRACE="$2"; shift 2;; --no-census) NO_CENSUS=1; shift;; --wave-size) WSIZE="$2"; shift 2;; --max-apps) MAXAPPS="$2"; shift 2;; --silent-max-apps) SILENTMAX="$2"; shift 2;; --order) ORDER="$2"; shift 2;; --isolate) ISOLATE="$2"; shift 2;; --isolate=*) ISOLATE="${1#*=}"; shift;; --max-inflight) MAXINFLIGHT="$2"; shift 2;; --max-inflight=*) MAXINFLIGHT="${1#*=}"; shift;; --free-ips) FREE_IPS="$2"; shift 2;; --services) SVCRE="$2"; shift 2;; --survey) SURVEY=1; shift;; --survey-max) SURVEY_MAX="$2"; shift 2;; --survey-max=*) SURVEY_MAX="${1#*=}"; shift;;
  -*) echo "!! unknown option '$1' -- this build does not know it (a stale copy? see VERSION / git log); nothing done"; exit 1;;   # 2026-12-03: an old copy silently dropped --spaces and read the spaces file as the report
  *) [ -z "$ARG" ] || { echo "!! unexpected argument '$1' (already have '$ARG'); nothing done"; exit 1; }; ARG="$1"; shift;; esac; done
PLAN="$RUN/waves.tsv"; LEDGER="$RUN/ledger.jsonl"
[ -z "$SPACES_FILE$DONE_RUN" ] || [ "$SUB" = plan ] || { echo "!! --spaces / --done are plan options (got: $SUB)"; exit 1; }
# --survey (apply only, non-production): a restart/verify failure no longer rolls the service back at once -- the app is
# left as it is, the service's other apps are still tried, and the service rolls back after its last app (or after
# --survey-max N failed apps, default 3). One value, validated once, here (review 2026-12-02 lesson).
[ -z "$SURVEY$SURVEY_MAX" ] || [ "$SUB" = apply ] || { echo "!! --survey / --survey-max are apply options (got: $SUB); nothing done"; exit 1; }
[ -z "$SURVEY_MAX" ] || [ -n "$SURVEY" ] || { echo "!! --survey-max needs --survey; nothing done"; exit 1; }
[ -z "$SURVEY_MAX" ] || [[ "$SURVEY_MAX" =~ ^[1-9][0-9]*$ ]] || { echo "!! --survey-max: a whole number above 0 (failed apps per service before it rolls back), got '$SURVEY_MAX'; nothing done"; exit 1; }
# one form for a wave number everywhere (review 2026-12-02: "00", "+0" and "0.0" passed a string guard and reached awk/jq as 0)
[ -z "$WAVE" ] || [[ "$WAVE" =~ ^(0|[1-9][0-9]*)$ ]] || { echo "!! --wave: a whole number (no sign, no leading zero), got '$WAVE'"; exit 1; }
[ -z "$WAVES" ] || [[ "$WAVES" =~ ^(0|[1-9][0-9]*)(-(0|[1-9][0-9]*))?$ ]] || { echo "!! --waves: A-B with whole numbers, got '$WAVES'"; exit 1; }
# wave 0 = the previous phase's record, imported by plan --done: read, confirm, retire, roll back -- never run again
wave0_guard(){ case " $1 " in *" 0 "*) echo "!! wave 0 holds the previous phase's record (plan --done): nothing to $SUB there -- status --wave 0, confirm, retire and rollback work on it"; exit 1;; esac; }


# ---- plan: merged/aggregated report -> waves.tsv (detailed, stays in env) + plan-summary.md (aggregates only)
#   migrate.sh plan <merged_report.csv|aggregated_report.csv> [--run <dir>] [--wave-size N] [--max-apps M] [--order easy|hard]
#   --wave-size N  max services per wave (default 10)      --max-apps M  max app restarts per wave (default 40)
#   --silent-max-apps S  restart cap for waves made only of SILENT services (no live consumer; default 120)
#                        -- nobody observes them, so they can be batched large
#   --order easy   (default) silent services first (no live consumer), then islands, then shared, then multi-service
#   --order hard   largest components first
#   --services <ERE>  only services whose NAME matches (e.g. '^sim-redis-' in SBX); others are
#                     excluded and counted -- the scan covers the whole foundation
#   --isolate hazard,no-binding,windows   (any subset; asked 2026-10-23 for the NP Sunday run) pack the
#                     components that carry one of these connection flags into their own waves, numbered
#                     LAST, one class per wave: every other wave then carries none of the isolated classes
#                     (a class NOT named stays in the normal waves) (hazard = pinned ref to fix, preflight FAILs the wave until then; no-binding =
#                     team re-points by hand; windows = restart behaviour not yet drilled). A component
#                     carries a class when ANY of its connections does (a component is never split); with
#                     several, the most blocked wins: hazard > no-binding > windows. Caps unchanged.
# Rows whose method is not cf-bind (static-ref / unknown / api-error) get flag no-binding:<method>:
# the app consumes the Redis without a binding, so the tool cannot rebind it -- dry-run/apply list
# it as a TEAM action (update env / UPS / config) and skip it.
# Waves = connected components of the app<->service binding graph (an app and every service it
# is bound to travel together => one restart per app), packed largest-first, max N services per
# wave (a component larger than N gets its own wave). Services keyed by GUID (DESIGN 1a).
# shared by both awk passes of plan: the --spaces list (one token per line: 'space' or 'org/space') and the scope test
# a token is "space" (exact, any org), "org/space" (exact), "~ERE" (every space whose lower-cased name matches the
# lower-cased ERE, any org -- "~dev" = any space with dev in its name) or "org/~ERE" (the same inside one org)
AWK_SCOPE='function load_scope(f,  line, i){ nsp=0; if (f=="") return; while ((getline line < f) > 0) { if (line=="") continue; nsp++
      i=index(line,"/"); if (i && substr(line,i+1,1)=="~") { sp_ore[line]=substr(line,1,i-1); sp_orx[line]=tolower(substr(line,i+2)) }
      else if (substr(line,1,1)=="~") sp_re[line]=tolower(substr(line,2)); else if (i) sp_os[line]=1; else sp_s[line]=1 } close(f) }
    function inscope(o,s,  t,ls){ if ((o "/" s) in sp_os) { spused[o "/" s]=1; return 1 } if (s in sp_s) { spused[s]=1; return 1 }
      ls=tolower(s); for (t in sp_re) if (ls ~ sp_re[t]) { spused[t]=1; return 1 }
      for (t in sp_ore) if (o==sp_ore[t] && ls ~ sp_orx[t]) { spused[t]=1; return 1 }
      return 0 }
'
cmd_plan(){
  local rep="$1"; [ -s "$rep" ] || { echo "usage: migrate.sh plan <report.csv> [--run dir] [--services ERE] [--spaces FILE] [--done OLD-RUN-DIR] [--wave-size N] [--max-apps N] [--isolate hazard,no-binding,windows]"; exit 1; }
  # --isolate: one normalised list (no blanks, no duplicates, no empty tokens) is what the shell validates AND what awk splits
  #   (review 2026-10-23: "hazard, windows" passed validation and awk looked up " windows" -> silently not isolated)
  if [ -n "$ISOLATE" ]; then
    local c norm="" seen=","; local -a toks; IFS=, read -ra toks <<< "$(printf '%s' "$ISOLATE" | tr -d '[:space:]')"
    for c in "${toks[@]}"; do [ -n "$c" ] || continue
      case "$c" in hazard|no-binding|windows) ;; *) echo "!! --isolate: unknown class '$c' (known: hazard, no-binding, windows) -- nothing written"; exit 1;; esac
      case "$seen" in *",$c,"*) ;; *) norm="${norm:+$norm,}$c"; seen="$seen$c,";; esac
    done
    [ -n "$norm" ] || { echo "!! --isolate: no class given (known: hazard, no-binding, windows) -- nothing written"; exit 1; }
    ISOLATE="$norm"
  fi
  mkdir -p "$RUN"
  # --spaces FILE (2026-12-02): the spaces this phase may touch. Comma- or newline-separated, # comments, a token is
  #   'space' (that space in any org) or 'org/space'. Normalised ONCE here into $RUN/.spaces.lst; both awk passes below read
  #   that file (one value, one parser). A component is in scope when EVERY service and app of it sits in a listed space;
  #   a component with members on both sides is HELD BACK (never split, never silently included), one entirely outside is
  #   out of scope. Both go to held-back.tsv (names) and to the summary as counts.
  local spl=""
  if [ -n "$SPACES_FILE" ]; then
    [ -s "$SPACES_FILE" ] || { echo "!! --spaces: $SPACES_FILE missing or empty -- nothing written"; exit 1; }
    spl="$RUN/.spaces.lst"
    tr -d '\r' < "$SPACES_FILE" | sed 's/#.*//' | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep . | LC_ALL=C sort -u > "$spl"
    [ -s "$spl" ] || { echo "!! --spaces: $SPACES_FILE has no space names (comma- or newline-separated; 'space' or 'org/space'; # comments) -- nothing written"; rm -f "$spl"; exit 1; }
    if grep -q '/.*/' "$spl"; then echo "!! --spaces: a token has two slashes -- 'space', 'org/space', '~ERE' or 'org/~ERE' only: $(grep '/.*/' "$spl" | head -3 | paste -sd' ' -) -- nothing written"; rm -f "$spl"; exit 1; fi
    local tok re   # every ~ERE must compile in awk (the bastion's mawk and this awk alike) before anything is written
    while read -r tok; do re="${tok#*~}"; [ "$re" != "$tok" ] || continue
      [ -n "$re" ] || { echo "!! --spaces: '$tok' has no pattern after ~ -- nothing written"; rm -f "$spl"; exit 1; }
      printf 'x\n' | awk -v re="$(printf '%s' "$re" | tr 'A-Z' 'a-z')" '$0 ~ re {exit 0} {exit 0}' 2>/dev/null || { echo "!! --spaces: '$tok' is not a valid pattern (ERE) -- nothing written"; rm -f "$spl"; exit 1; }
    done < <(grep '~' "$spl")
  fi
  # --done OLD (2026-12-02): the previous phase's run directory. Every service its ledger touched is classified here:
  #   done = renamed both ways (not undone) and every bound pair's last event is verify ok (confirmed / retired included);
  #   open = anything else it touched (rolled back, staged only, half done). done services leave the report (their standby
  #   has no consumers; one that still has is listed), open ones are planned again under their base name. After the plan,
  #   done services are appended as WAVE 0 and their ledger lines imported with wave 0; open services that made it into the
  #   new plan get their old lines under the new wave number (so status shows the rollback and apply redoes what follows it).
  local donel=""
  if [ -n "$DONE_RUN" ]; then
    [ -s "$DONE_RUN/waves.tsv" ] && [ -s "$DONE_RUN/ledger.jsonl" ] || { echo "!! --done: $DONE_RUN needs waves.tsv and ledger.jsonl (the previous phase's run directory) -- nothing written"; exit 1; }
    [ "$(cd "$DONE_RUN" && pwd -P)" != "$(cd "$RUN" && pwd -P)" ] || { echo "!! --done: the previous run directory must differ from --run $RUN -- plan into a new one (runs/<env>-2) -- nothing written"; exit 1; }
    [ ! -s "$LEDGER" ] || { echo "!! --done: $LEDGER exists -- the previous phase is imported once, into an empty ledger; move it aside or use another --run -- nothing written"; exit 1; }
    donel="$RUN/.done.tsv"
    jq -R -c 'fromjson? // empty' "$DONE_RUN/ledger.jsonl" | jq -rs --slurpfile pairs <(awk -F'\t' 'NR>1 && $12 !~ /no-binding:/ {print $4 "\t" $9 "\t" $1}' "$DONE_RUN/waves.tsv" | jq -R 'split("\t") | {s:.[0], a:.[1], w:(.[2]|tonumber)}' | jq -s .) '
      $pairs[0] as $P
      | map(select((.service|type)=="string" and .service != "" and .step != "name-sync" and .step != "name-check")) | group_by(.service) | map(
          .[0].service as $s
          | (map(select(.app=="" and .step=="rename-standby" and (.outcome=="ok" or .outcome=="undone"))) | last) as $rs
          | (map(select(.app=="" and .step=="rename-valkey"  and (.outcome=="ok" or .outcome=="undone"))) | last) as $rv
          | (map(select(.app=="" and .step=="create-valkey")) | last) as $cv
          # the valkey carries the production name when it was renamed from staged (rename-valkey ok) OR created on the day
          #   under that name (create-valkey ok whose note lacks "(staged") and never renamed back -- same rule as write_inventory
          | (($rv != null and $rv.outcome=="ok") or ($cv != null and $cv.outcome=="ok" and ($cv.note|test("\\(staged")|not) and ($rv == null or $rv.outcome!="undone"))) as $named
          | ([$P[] | select(.s==$s)]) as $pp
          | (map(select(.outcome!="undone"))) as $ev
          | ($pp | map(.a) | unique | map(. as $a | ($ev | map(select(.app==$a)) | last) as $l | ($l != null and $l.step=="verify" and $l.outcome=="ok")) | all) as $allv
          | (($pp|length) > 0 and $rs != null and $rs.outcome=="ok" and $named and $allv) as $done
          | [$s, (if $done then "done" else "open" end), (($pp[0].w // 0)|tostring)] | @tsv)
      | .[]' > "$donel" || { echo "!! --done: could not read $DONE_RUN/ledger.jsonl -- nothing written"; rm -f "$donel"; exit 1; }
    [ -s "$donel" ] || { echo "!! --done: $DONE_RUN/ledger.jsonl touched no service -- nothing to import, nothing written"; rm -f "$donel"; exit 1; }
  elif [ -s "$LEDGER" ]; then
    if [ -n "$(jq -R -c 'fromjson? // empty | select(.src != null)' "$LEDGER" | head -1)" ]; then
      echo "!! $LEDGER holds an imported record (plan --done) -- a plain plan would drop its wave 0 and renumber its waves; move the ledger aside or plan into another --run -- nothing written"; exit 1; fi
    echo "!! note: $LEDGER exists -- its wave numbers belong to the previous plan and status --wave N would mix them; move it aside (RUNBOOK §3b) or plan --done <that run dir> into a new --run"
  fi
  local heldf="$RUN/held-back.tsv" chkf="$RUN/phase1-check.tsv"; rm -f "$heldf" "$chkf" "$RUN/.open-reason.tsv"
  awk -F',' -v OFS='\t' -v wsize="${WSIZE:-10}" -v maxapps="${MAXAPPS:-40}" -v silentmax="${SILENTMAX:-120}" -v order="${ORDER:-easy}" -v svcre="$SVCRE" -v isolate="$ISOLATE" -v run="$RUN" -v now="$(date -u +%FT%TZ)" \
      -v spl="$spl" -v donel="$donel" -v heldf="$heldf" -v chkf="$chkf" "$AWK_SCOPE"'
    function find(x){ while (par[x]!=x) { par[x]=par[par[x]]; x=par[x] } return x }
    function union(a,b,  ra,rb){ ra=find(a); rb=find(b); if (ra!=rb) par[rb]=ra }
    function plan_of(dep,  p){ p=dep; sub(/^(redis|valkey)-/,"",p); sub(/-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/,"",p); return p }
    # --isolate classes, ranked by how blocked their wave is (a component with several takes the highest)
    BEGIN { rank["windows"]=1; rank["no-binding"]=2; rank["hazard"]=3; cname[0]="-"; cname[1]="windows"; cname[2]="no-binding"; cname[3]="hazard"
            niso=split(isolate, it, ","); for (i=1;i<=niso;i++) if (it[i]!="") iso[it[i]]=1
            load_scope(spl)
            if (donel!="") { while ((getline line < donel) > 0) { n=split(line, dd, "\t"); if (n>=2) dcat[dd[1]]=dd[2] } close(donel)
              print "kind","service","service_guid","app","app_guid","app_org","app_space","method","live" > chkf } }
    NR==1 { for (i=1;i<=NF;i++) col[$i]=i; LIVE=("ever_live" in col)?col["ever_live"]:col["live_connection"]; next }
    {
      gsub(/\r$/,"")
      ag=$col["app_guid"]; sg=$col["service_instance_guid"]; name=$col["redis_service_name"]
      # --done: a done service is out of the report (its standby should have no consumer -- one that has is listed); a
      #   standby-named service the record does not know is listed and dropped; an open one is planned again under its base name
      if (donel!="" && sg!="" && (sg in dcat) && dcat[sg]=="done") { ndonerows++
        if (ag!="" || $col["app_name"] ~ /^EXTERNAL/) { nstill++; print "standby-still-used", name, sg, $col["app_name"], ag, $col["org"], $col["space"], $col["method"], $LIVE > chkf }
        next }
      if (donel!="" && name ~ /-redis-standby$/ && !(sg in dcat)) { nunkstd++; print "standby-not-in-record", name, sg, $col["app_name"], ag, $col["org"], $col["space"], $col["method"], $LIVE > chkf; next }
      if (donel=="" && name ~ /-redis-standby$/) nstdnodone++
      if (sg!="") sgseen[sg]=1
      if ($col["redis_deployment"] ~ /^valkey-/) { vkrows++; next }   # a Valkey consumer (RCD_INCLUDE_VALKEY scan): never a Redis to migrate
      if (ag=="" || sg=="" || sg=="?" || $col["app_name"] ~ /^EXTERNAL/) { skipped++; next }
      if ($col["deployment_exists"]=="no") { ghosts[sg]=1; ghostrows++; next }
      if (donel!="" && (sg in dcat)) sub(/-redis-standby$/, "", name)
      if (svcre!="" && name !~ svcre) { excluded[sg]=1; exrows++; next }
      k=ag SUBSEP sg; if (k in seen) next; seen[k]=1; rows++
      if (donel!="" && (sg in dcat)) popen[sg]=1
      if ($col["method"]!="cf-bind") { nob[k]=$col["method"]; nnob++ }
      app[ag]=$col["app_name"]; aorg[ag]=$col["org"]; asp[ag]=$col["space"]
      if (aplat[ag]!="windows") aplat[ag]=$col["platform"]   # sticky: one row saying windows makes the app windows (the merge fills platform per pair; review 2026-10-23)
      svc[sg]=name; sorg[sg]=$col["redis_service_org"]; ssp[sg]=$col["redis_service_space"]
      splan[sg]=plan_of($col["redis_deployment"]); sdep[sg]=$col["redis_deployment"]
      edge[rows]=k
      if ($col["method"]=="cf-bind" && $col["static_ref"]!="") { hz[k]=1; nhz++; hzapp[ag]=1 }
      if ($LIVE=="no") { idle[k]=1; nidle++ } else live[k]=1
      if ($col["org"]!=$col["redis_service_org"] || $col["space"]!=$col["redis_service_space"]) { xs[k]=1; xsvc[sg]=1 }
      nbound[ag]++; sapps[sg]++
      if (!("a"ag in par)) par["a"ag]="a"ag; if (!("s"sg in par)) par["s"sg]="s"sg; union("a"ag,"s"sg)
    }
    END {
      # components
      for (a in app) { r=find("a"a); capp[r]++; cmembers_a[r]=cmembers_a[r] " " a }
      for (sg in svc){ r=find("s"sg); csvc[r]++; cmembers_s[r]=cmembers_s[r] " " sg; comp_of[sg]=r }
      nc=0; for (r in csvc) { cl[++nc]=r }
      # live apps per component (0 = silent: every connection idle)
      for (i=1;i<=rows;i++){ k=edge[i]; split(k,kk,SUBSEP); if (k in live) clive[find("s"kk[2])]++ }
      # --spaces: a component is in scope when EVERY service and app of it sits in a listed space; otherwise it is held --
      #   "shared" (members on both sides: the warning) or "outside" (every member elsewhere). Held members (hs/ha/hk) are
      #   skipped by the packing, the files and every count below; they are written to held-back.tsv instead.
      nheld=0; hrows=0
      if (spl!="") for (i=1;i<=nc;i++) { r=cl[i]; nin=0; nout=0
        n=split(cmembers_s[r], ms, " "); for (j=1;j<=n;j++) if (inscope(sorg[ms[j]], ssp[ms[j]])) nin++; else nout++
        n=split(cmembers_a[r], ma, " "); for (j=1;j<=n;j++) if (inscope(aorg[ma[j]], asp[ma[j]])) nin++; else nout++
        if (nout==0) continue
        held[r]=(nin>0)?"shared":"outside"; nheld++; hcomp[held[r]]++; hsvc[held[r]]+=csvc[r]; happ[held[r]]+=capp[r]
        n=split(cmembers_s[r], ms, " "); for (j=1;j<=n;j++) hs[ms[j]]=1
        n=split(cmembers_a[r], ma, " "); for (j=1;j<=n;j++) ha[ma[j]]=1 }
      for (i=1;i<=rows;i++){ k=edge[i]; split(k,kk,SUBSEP); if (kk[2] in hs) { hk[k]=1; hrows++; if (k in nob) nnob--; if (k in hz) nhz--; if (k in idle) nidle-- } }
      # --isolate: the class of a connection is decided by the SAME facts as its flags in waves.tsv below (hz[k], nob[k],
      #   aplat[app] -- the platform of the app, not of the row: review 2026-10-23); a component takes the highest class
      #   of any of its connections (0 = normal; a component is never split)
      for (i=1;i<=nc;i++) ccls[cl[i]]=0
      for (i=1;i<=rows;i++){ k=edge[i]; split(k,kk,SUBSEP); c=0
        if (("windows" in iso) && aplat[kk[1]]=="windows") c=rank["windows"]
        if (("no-binding" in iso) && (k in nob) && c<rank["no-binding"]) c=rank["no-binding"]
        if (("hazard" in iso) && (k in hz) && c<rank["hazard"]) c=rank["hazard"]
        r=find("s"kk[2]); if (c>ccls[r]) ccls[r]=c }
      # sort key: class first (normal components before isolated ones, isolated in class order), then
      #   easy = (silent first, then by services asc, apps asc); hard = services desc, apps desc
      for (i=1;i<=nc;i++){ r=cl[i]; if (order=="hard") skey[r]=sprintf("%d%05d%05d", ccls[r], 99999-csvc[r], 99999-capp[r]); else skey[r]=sprintf("%d%d%05d%05d", ccls[r], (clive[r]>0?1:0), csvc[r], capp[r]) }
      for (i=2;i<=nc;i++){ v=cl[i]; j=i-1; while (j>0 && skey[cl[j]]>skey[v]) { cl[j+1]=cl[j]; j-- } cl[j+1]=v }
      # pack into waves: both caps -- services per wave AND app restarts per wave
      # silent components (no live consumer anywhere) get their own, larger caps: nobody observes them
      # a wave holds one kind (silent/live) and one class (normal / an --isolate class): a change of either closes it
      w=1; used=0; usedapps=0; wsil=-1; wcls=-1
      for (i=1;i<=nc;i++) { r=cl[i]; if (r in held) continue; sil=(clive[r]==0)?1:0
        capA=sil?silentmax:maxapps; capS=sil?wsize*3:wsize
        if ((used>0 && used+csvc[r] > capS) || (usedapps>0 && usedapps+capp[r] > capA) || (wsil>=0 && wsil!=sil) || (wcls>=0 && wcls!=ccls[r])) { w++; used=0; usedapps=0 }
        wsil=sil; wcls=ccls[r]; wclass[w]=ccls[r]
        cw[r]=w; used+=csvc[r]; usedapps+=capp[r]; wsvc[w]+=csvc[r]; wapp[w]+=capp[r]; wcomp[w]++; if (sil) wsilent[w]+=csvc[r]
        if (ccls[r]>0) { icomp[ccls[r]]++; isvc[ccls[r]]+=csvc[r]; iapp[ccls[r]]+=capp[r]; if (!(ccls[r] in iwlo)) iwlo[ccls[r]]=w; iwhi[ccls[r]]=w }
        if (csvc[r]>capS || capp[r]>capA) { w++; used=0; usedapps=0; wsil=-1; wcls=-1 }   # an oversized component owns its wave
      }
      nw=w; if (used==0) nw=w-1
      # ---- waves.tsv (detailed; stays in the env)
      f=run "/waves.tsv"
      print "wave","component","service","service_guid","service_org","service_space","valkey_plan","app","app_guid","app_org","app_space","flags" > f
      if (spl!="") print "wave","component","service","service_guid","service_org","service_space","valkey_plan","app","app_guid","app_org","app_space","flags","held" > heldf
      for (i=1;i<=rows;i++) { k=edge[i]; split(k, kk, SUBSEP); ag=kk[1]; sg=kk[2]; r=comp_of[sg]
        fl=""; if (k in hz) fl=fl "hazard,"; if (k in idle) fl=fl "idle,"; if (k in xs) fl=fl "cross-space,"
        if (nbound[ag]>1) fl=fl "multi-bound,"; if (aplat[ag]=="windows") fl=fl "windows,"
        if (k in nob) { m=nob[k]; gsub(/[ :]+/,"-",m); fl=fl "no-binding:" m "," }
        if (sg in popen) fl=fl "phase1-open,"
        sub(/,$/,"",fl)
        cid=substr(r,2,8)
        if (r in held) { print "-", cid, svc[sg], sg, sorg[sg], ssp[sg], splan[sg], app[ag], ag, aorg[ag], asp[ag], fl, held[r] > heldf; continue }
        print cw[r], cid, svc[sg], sg, sorg[sg], ssp[sg], splan[sg], app[ag], ag, aorg[ag], asp[ag], fl > f
        wteams[cw[r] SUBSEP aorg[ag]]=1
      }
      # ---- components.tsv (detailed)
      g=run "/components.tsv"; print "component","wave","services","apps","service_names" > g
      for (i=1;i<=nc;i++) { r=cl[i]; if (r in held) continue; names=""; n=split(cmembers_s[r], ms, " "); for (j=1;j<=n;j++) names=names (names==""?"":";") svc[ms[j]]
        print substr(r,2,8), cw[r], csvc[r], capp[r], names > g }
      # ---- plan-summary.md (AGGREGATES ONLY -- safe to share); every count below is over the PLANNED part (held members skipped)
      h=run "/plan-summary.md"
      rows-=hrows; nc-=nheld
      nsvc=0; for (sg in svc) if (!(sg in hs)) nsvc++; napp=0; for (a in app) if (!(a in ha)) napp++
      nmb=0; for (a in app) if (!(a in ha) && nbound[a]>1) nmb++
      nxsvc=0; for (sg in xsvc) if (!(sg in hs)) nxsvc++; nhzapp=0; for (a in hzapp) if (!(a in ha)) nhzapp++
      nwin=0; for (a in app) if (!(a in ha) && aplat[a]=="windows") nwin++
      norg=0; for (a in app) if (!(a in ha) && !(aorg[a] in orgs)) { orgs[aorg[a]]=1; norg++ }
      ng=0; for (x in ghosts) ng++
      # idle-only services: every connection idle
      for (i=1;i<=rows+hrows;i++){ k=edge[i]; split(k,kk,SUBSEP); if (k in live) slive[kk[2]]=1 }
      nidlesvc=0; for (sg in svc) if (!(sg in hs) && !(sg in slive)) nidlesvc++
      # component histogram
      for (i=1;i<=nc+nheld;i++){ r=cl[i]; if (r in held) continue; key=(csvc[r]==1 && capp[r]==1)?"1 svc / 1 app": (csvc[r]==1)?"1 svc / n apps": (csvc[r]<=3)?"2-3 svcs":(csvc[r]<=10)?"4-10 svcs":">10 svcs"; hist[key]++ }
      printf "# Migration plan summary (aggregates only)\n\ngenerated %s from %s\n\n", now, FILENAME > h
      printf "| metric | value |\n|---|---|\n" > h
      printf "| connections (app↔service, deduped) | %d |\n| services | %d |\n| apps | %d |\n| orgs (≈teams) | %d |\n", rows, nsvc, napp, norg > h
      nex=0; for (x in excluded) nex++
      printf "| rows skipped (external / no guid) | %d |\n| rows on a Valkey deployment (already migrated; never planned) | %d |\n| ghost services excluded (no deployment) | %d (%d rows) |\n", skipped, vkrows+0, ng, ghostrows > h
      if (svcre!="") printf "| services excluded by --services %s | %d (%d rows) |\n", svcre, nex, exrows > h
      printf "| connections WITHOUT a binding (static-ref / unknown -> team action, tool skips) | %d |\n", nnob > h
      printf "| multi-bound apps (2+ services → 1 restart per wave) | %d |\n| services used across spaces/orgs (joint window + sharing) | %d |\n", nmb, nxsvc > h
      printf "| hazard apps (cf-bind + pinned ref) | %d (%d connections) |\n| idle connections (no live seen) | %d |\n| services with NO live connection at all | %d |\n| windows apps | %d |\n\n", nhzapp, nhz, nidle, nidlesvc, nwin > h
      printf "## Binding-graph components: %d\n\n| shape | count |\n|---|---|\n", nc > h
      for (key in hist) printf "| %s | %d |\n", key, hist[key] > h
      # apps-per-service distribution (how heavy are the shared services)
      for (sg in svc){ if (sg in hs) continue; n=sapps[sg]; b=(n==1)?"1 app":(n<=5)?"2-5 apps":(n<=20)?"6-20 apps":(n<=50)?"21-50 apps":">50 apps"; aps[b]++; if (n>maxaps) maxaps=n }
      printf "\n## Apps per service\n\n| apps bound | services |\n|---|---|\n" > h
      for (b in aps) printf "| %s | %d |\n", b, aps[b] > h
      printf "\nmost-shared service: %d apps (one restart each when its wave runs)\n", maxaps > h
      # services per plan: the Valkey plan mirrors the Redis plan, so this is the VM/disk/quota input (asked 2026-10-21)
      for (sg in svc) if (!(sg in hs)) pc[splan[sg]]++
      printf "\n## Services per plan (each gets a Valkey of the same plan -- vCPU / disk / quota input)\n\n| plan | services |\n|---|---|\n" > h
      for (p in pc) printf "| %s | %d |\n", p, pc[p] > h
      # largest components by size, independent of wave ordering
      nb=0; for (i=1;i<=nc+nheld;i++) if (!(cl[i] in held)) big[++nb]=cl[i]
      for (i=2;i<=nc;i++){ v=big[i]; j=i-1; while (j>0 && (csvc[big[j]]<csvc[v] || (csvc[big[j]]==csvc[v] && capp[big[j]]<capp[v]))) { big[j+1]=big[j]; j-- } big[j+1]=v }
      printf "\nlargest components (services/apps): " > h
      for (i=1;i<=5 && i<=nc;i++) printf "%s%d/%d", (i>1?", ":""), csvc[big[i]], capp[big[i]] > h
      printf "\n\n## Wave proposal (live waves: max %d services / %d restarts; silent waves: max %d services / %d restarts; order=%s%s)\n\n| wave | services | silent svcs | apps (restarts) | components | orgs |%s\n|---|---|---|---|---|---|%s\n", wsize, maxapps, wsize*3, silentmax, order, (isolate!=""?"; isolate="isolate:""), (isolate!=""?" class |":""), (isolate!=""?"---|":"") > h
      for (w=1;w<=nw;w++){ t=0; for (x in wteams){ split(x,xx,SUBSEP); if (xx[1]==w) t++ }
        printf "| %d | %d | %d | %d | %d | %d |%s\n", w, wsvc[w], wsilent[w]+0, wapp[w], wcomp[w], t, (isolate!=""?" "cname[wclass[w]]" |":"") > h }
      if (isolate!="") {   # the isolated classes: what waits for a team / a drill, and how much of the plan it is
        printf "\n## Isolated waves (--isolate %s): packed last, one class per wave\n\nA component carries a class when ANY of its connections does (a component is never split); with several, the most blocked wins: hazard > no-binding > windows.\n\n| class | waves | components | services | apps (restarts) |\n|---|---|---|---|---|\n", isolate > h
        nisoc=0; nisos=0; nisoa=0
        for (c=3;c>=1;c--) if (cname[c] in iso) { if (c in icomp) printf "| %s | %d-%d | %d | %d | %d |\n", cname[c], iwlo[c], iwhi[c], icomp[c], isvc[c], iapp[c] > h; else printf "| %s | - | 0 | 0 | 0 |\n", cname[c] > h; nisoc+=icomp[c]; nisos+=isvc[c]; nisoa+=iapp[c] }
        niw=0; for (w=1;w<=nw;w++) if (wclass[w]>0) niw++
        printf "\nisolated in total: %d of %d components, %d of %d services, %d of %d apps in the last %d wave(s); the other %d wave(s) carry none of these classes\n", nisoc, nc, nisos, nsvc, nisoa, napp, niw, nw-niw > h
      }
      if (spl!="") {   # --spaces: what the list selected, what it held back, what it left out -- counts only
        nmatched=0; for (t in spused) nmatched++; nunm=0; unm=""
        for (t in sp_os) if (!(t in spused)) { nunm++; unm=unm " " t }; for (t in sp_s) if (!(t in spused)) { nunm++; unm=unm " " t }
        for (t in sp_re) if (!(t in spused)) { nunm++; unm=unm " " t }; for (t in sp_ore) if (!(t in spused)) { nunm++; unm=unm " " t }
        printf "\n## Scope (--spaces: %d token(s), %d matched a space of the report, %d matched nothing)\n\n| part | components | services | apps |\n|---|---|---|---|\n", nsp, nmatched, nunm > h
        printf "| planned (every member in a listed space) | %d | %d | %d |\n", nc, nsvc, napp > h
        printf "| held back: shared with an unlisted space (a component is never split) | %d | %d | %d |\n", hcomp["shared"]+0, hsvc["shared"]+0, happ["shared"]+0 > h
        printf "| out of scope: every member in an unlisted space | %d | %d | %d |\n", hcomp["outside"]+0, hsvc["outside"]+0, happ["outside"]+0 > h
        printf "\nheld-back.tsv (stays in the environment) lists every held and out-of-scope connection with the reason.\n" > h
        printf "plan: --spaces: %d token(s) (%d matched, %d matched nothing%s); held back %d component(s) / %d service(s) / %d app(s) shared with unlisted spaces; %d / %d / %d out of scope -> %s/held-back.tsv\n", nsp, nmatched, nunm, (nunm>0 ? ":" unm : ""), hcomp["shared"]+0, hsvc["shared"]+0, happ["shared"]+0, hcomp["outside"]+0, hsvc["outside"]+0, happ["outside"]+0, run
      }
      if (donel!="") { print ndonerows+0, nstill+0, nunkstd+0 > (run "/.plan-done.stats")
        for (g in dcat) if (dcat[g]=="open" && !((g in svc) && !(g in hs))) print g "\t" ((g in hs) ? "held-back:" held[comp_of[g]] : (g in ghosts) ? "ghost-no-deployment" : (g in excluded) ? "excluded-by-services" : (g in sgseen) ? "no-consumer-row" : "not-in-report") > (run "/.open-reason.tsv") }
      else if (nstdnodone>0) printf "!! %d report row(s) name a *-redis-standby service: leftovers of a previous phase? plan --done <that run dir> drops the finished ones and plans the open ones again\n", nstdnodone
      printf "\nIP headroom needed: %d Valkeys in total (one per service); per wave as above.\n", nsvc > h
      printf "\nDetailed files (stay in the environment): waves.tsv, components.tsv\n" > h
      printf "plan: %d connections, %d services, %d apps -> %d component(s) in %d wave(s)\n", rows, nsvc, napp, nc, nw
      if (isolate!="") printf "plan: --isolate %s: %d component(s) / %d service(s) / %d app(s) in the last %d wave(s); %d wave(s) carry none of these classes\n", isolate, nisoc, nisos, nisoa, niw, nw-niw
      printf "plan: wrote %s/waves.tsv, %s/components.tsv (detailed) and %s/plan-summary.md (aggregates only -- shareable)\n", run, run, run
    }' "$rep" || { rm -f "$donel"; return 1; }
  [ -n "$DONE_RUN" ] || return 0
  plan_import_done "$spl" "$donel" "$chkf"
}

# plan_import_done <spaces list|""> <done list> <check file>: the second half of plan --done. Appends the previous phase's
#   rows that are not planned again as wave 0 -- the done services (flag phase1) and the open ones that did not make it into
#   this plan (flag phase1-open; held back, out of scope, ghost, excluded, no consumer row, gone), with scope:in|out under
#   --spaces -- and imports their ledger lines with wave 0; the re-planned open services' lines come under their new wave.
#   Nothing of the record is lost: the next phase's plan --done reads it all from this directory (review 2026-12-02, 4).
#   Everything is built in temp files and moved at the end: a failure leaves no half plan (the awk's files are removed too).
plan_import_done(){
  local spl="$1" donel="$2" chkf="$3" old="$DONE_RUN" nd ns nu
  read -r nd ns nu < "$RUN/.plan-done.stats"; rm -f "$RUN/.plan-done.stats"
  local w0="$RUN/.wave0.tsv" map="$RUN/.wave-map.json" ltmp="$LEDGER.tmp" reasons="$RUN/.open-reason.tsv"
  [ -e "$reasons" ] || : > "$reasons"
  fail_import(){ echo "!! --done: $1 -- nothing written (plan files removed)"; rm -f "$PLAN" "$RUN/components.tsv" "$RUN/plan-summary.md" "$RUN/held-back.tsv" "$chkf" "$w0" "$map" "$ltmp" "$donel" "$reasons" "$RUN/.open.tsv"; exit 1; }
  # open services: in the new plan -> guid \t new wave; not -> the awk's reason
  awk -F'\t' -v OFS='\t' '
    FILENAME==ARGV[1] { if ($2=="open") o[$1]=1; next }
    FILENAME==ARGV[2] { why[$1]=$2; next }
    FILENAME==ARGV[3] { if (FNR>1 && !($4 in nw)) nw[$4]=$1; next }
    END { for (g in o) { if (g in nw) print "replanned", g, nw[g]; else print "not-replanned", g, ((g in why) ? why[g] : "not-in-report") } }' \
    "$donel" "$reasons" "$PLAN" > "$RUN/.open.tsv" || fail_import "could not read $PLAN"
  local nopen nnot; nopen=$(grep -c '^replanned' "$RUN/.open.tsv"); nnot=$(grep -c '^not-replanned' "$RUN/.open.tsv")
  awk -F'\t' -v OFS='\t' 'FILENAME==ARGV[1] { if (FNR>1 && !($4 in nm)) nm[$4]=$3; next } $1=="not-replanned" { print "open-not-replanned", ($2 in nm ? nm[$2] : "?"), $2, "-", "-", "-", "-", $3, "-" }' "$old/waves.tsv" "$RUN/.open.tsv" >> "$chkf"
  # wave 0 rows: the OLD plan's rows of every service that is not planned again -- done (phase1) and open-not-replanned
  #   (phase1-open) -- verbatim but wave 0; a flag already there (a chained phase) is not repeated; scope:in|out with --spaces
  awk -F'\t' -v OFS='\t' -v spl="$spl" "$AWK_SCOPE"'
    function addflag(fl, x) { if (fl ~ ("(^|,)" x "(,|$)")) return fl; return (fl=="" ? "" : fl ",") x }
    BEGIN { load_scope(spl) }
    FILENAME==ARGV[1] { if ($2=="done") d[$1]="phase1"; next }
    FILENAME==ARGV[2] { if ($1=="not-replanned") d[$2]="phase1-open"; next }
    FNR==1 { next }
    ($4 in d) { fl=$12; gsub(/(^|,)scope:(in|out)/, "", fl); sub(/^,/, "", fl); fl=addflag(fl, d[$4])
      if (spl!="") fl=addflag(fl, (inscope($5,$6) && inscope($10,$11)) ? "scope:in" : "scope:out")
      $1=0; $12=fl; print }' "$donel" "$RUN/.open.tsv" "$old/waves.tsv" > "$w0" || fail_import "could not read $old/waves.tsv"
  # the ledger import: done and not-replanned -> wave 0, replanned open -> its new wave; every line keeps its fields and gets src
  { awk -F'\t' '$2=="done" {print $1 "\t0"}' "$donel"; awk -F'\t' '$1=="replanned" {print $2 "\t" $3} $1=="not-replanned" {print $2 "\t0"}' "$RUN/.open.tsv"; } \
    | jq -R 'split("\t") | {(.[0]): (.[1]|tonumber)}' | jq -s 'add // {}' > "$map" || fail_import "could not build the wave map"
  local nold nbad; nold=$(grep -c . "$old/ledger.jsonl"); nbad=$(( nold - $(jq -R -c 'fromjson? // empty' "$old/ledger.jsonl" | grep -c .) ))
  jq -R -c 'fromjson? // empty' "$old/ledger.jsonl" | jq -c --arg src "$old" --slurpfile m "$map" 'select(.service != null and $m[0][.service] != null) | .wave = $m[0][.service] | .src = $src' > "$ltmp" || fail_import "could not import $old/ledger.jsonl"
  local nl0 nlw nskip; nl0=$(jq -c 'select(.wave==0)' "$ltmp" | grep -c .); nlw=$(( $(grep -c . "$ltmp") - nl0 )); nskip=$(( nold - nbad - nl0 - nlw ))
  cat "$w0" >> "$PLAN"; mv "$ltmp" "$LEDGER"
  # phase 1 in numbers (no names): the summary section and the stdout lines (done = the phase1 rows of wave 0)
  local dsvc dapp dconn dret dconf dscope="" osvc
  dsvc=$(awk -F'\t' '$12 ~ /(^|,)phase1(,|$)/ && !s[$4]++' "$w0" | grep -c .); dapp=$(awk -F'\t' '$12 ~ /(^|,)phase1(,|$)/ && !s[$9]++' "$w0" | grep -c .); dconn=$(awk -F'\t' '$12 ~ /(^|,)phase1(,|$)/' "$w0" | grep -c .)
  osvc=$(awk -F'\t' '$12 ~ /(^|,)phase1-open(,|$)/ && !s[$4]++' "$w0" | grep -c .)
  dret=$(jq -c 'select(.wave==0 and .app=="" and .step=="retire" and .outcome=="ok") | .service' "$LEDGER" | sort -u | grep -c .)
  dconf=$(jq -c 'select(.wave==0 and .app=="" and .step=="confirm" and .outcome=="ok") | .service' "$LEDGER" | sort -u | grep -c .)
  [ -z "$spl" ] || dscope="| of which in the listed spaces (flag scope:in) | $(awk -F'\t' '$12 ~ /(^|,)phase1(,|$)/ && $12 ~ /scope:in/ && !s[$4]++' "$w0" | grep -c .) services, $(awk -F'\t' '$12 ~ /(^|,)phase1(,|$)/ && $12 ~ /scope:in/ && !s[$9]++' "$w0" | grep -c .) apps |"
  { printf '\n## Previous phase (--done %s)\n\n| part | count |\n|---|---|\n' "$old"
    printf '| migrated before, carried as wave 0 (flag phase1) | %d services, %d apps, %d connections |\n' "$dsvc" "$dapp" "$dconn"
    [ -z "$dscope" ] || printf '%s\n' "$dscope"
    printf '| of which confirmed / retired | %d / %d |\n' "$dconf" "$dret"
    printf '| touched before but not finished, planned again (flag phase1-open) | %d services |\n' "$nopen"
    printf '| touched before, NOT planned again -- carried in wave 0 with their history (flag phase1-open) | %d services (%d with rows) |\n' "$nnot" "$osvc"
    printf '| report rows of a finished service whose standby still has a consumer | %d |\n' "$ns"
    printf '| report rows of a *-redis-standby the record does not know | %d |\n' "$nu"
    printf '| ledger lines imported (wave 0 / re-planned) | %d / %d (%d unparsable, %d without a known service, skipped) |\n' "$nl0" "$nlw" "$nbad" "$nskip"
    printf '\nphase1-check.tsv (stays in the environment) names the not-planned-again services with the reason and the rows of the standby lines. Wave 0 is read-only for apply, provision, preflight and dry-run; status, provision-check, name-check, confirm, retire and rollback work on it. Run provision-check after this plan: it re-reads every wave 0 service from CF and BOSH.\n'; } >> "$RUN/plan-summary.md"
  echo "plan: --done $old: $dsvc service(s) / $dapp app(s) / $dconn connection(s) migrated before -> wave 0 ($dconf confirmed, $dret retired); $nopen open service(s) planned again (phase1-open), $nnot not planned again (carried in wave 0); ledger: $nl0 + $nlw line(s) imported, $nbad unparsable + $nskip without a known service skipped"
  [ "$((ns+nu+nnot))" = 0 ] || echo "plan: --done: $ns row(s) still use a finished service's standby, $nu row(s) name an unknown *-redis-standby, $nnot open service(s) not planned again -> $chkf (names and reasons; stays in the environment)"
  rm -f "$w0" "$map" "$RUN/.open.tsv" "$donel" "$reasons"
}

# ---- the ONE rule: an app's (or service's) state = its last ledger event -----------------------
# Emits TSV: service \t app \t state \t ts \t note      (app "" = service-level events)
ledger_lines(){ # every parsable line as compact JSON; a truncated/garbled line is skipped, not fatal
  [ -s "$LEDGER" ] || return 0
  jq -R -c 'fromjson? // empty' "$LEDGER"
}
ledger_bad(){ [ -s "$LEDGER" ] || { echo 0; return; }; echo $(( $(grep -c . "$LEDGER") - $(ledger_lines | grep -c .) )); }
ledger_states(){
  [ -s "$LEDGER" ] || return 0
  ledger_lines | jq -rs --arg w "$WAVE" '
    map(select(($w=="" or (.wave|tostring)==$w) and .step!="name-sync" and .step!="name-check" and .outcome!="undone"))   # name-sync/name-check are cosmetic (Blacksmith UI), an undo line is bookkeeping: none is a phase
    | group_by([.service, .app]) | map(last)                      # last event per (service, app)
    | .[] | [ .service, .app,
              (if .outcome=="ok" then .step else (.step + ":" + .outcome) end),
              .ts, .note,
              (if .step=="confirm" and .outcome=="ok"
               then ((.ts|fromdateiso8601) + ((((.note|capture("grace (?<h>[0-9]+)h")) // {h:"24"}).h|tonumber)*3600)
                     | strftime("%m-%d %H:%M"))
               else "" end) ] | @tsv'
}
wave_started(){ [ -s "$LEDGER" ] || { echo "-"; return; }
  ledger_lines | jq -r --arg w "$WAVE" 'select(($w=="" or (.wave|tostring)==$w) and .step!="name-check" and .src==null) | .ts' | sort | head -1 | cut -c12-19; }   # name-check runs days before the wave; imported lines (plan --done) are the previous phase's

cmd_status(){
  [ -s "$PLAN" ] || { echo "no $PLAN -- run: migrate.sh plan <merged_report.csv>"; exit 1; }
  local stop="no"; [ -e "$RUN/STOP" ] && stop="YES"
  local lock="free"; [ -s "$RUN/lock" ] && lock=$(cat "$RUN/lock")
  local started; started=$(wave_started)
  ledger_states > "$RUN/.states.tsv"
  awk -F'\t' -v OFS='\t' -v wave="$WAVE" -v started="$started" -v stop="$stop" -v lock="$lock" '
    function state_of(step,   s) {           # ledger step -> app state name
      s = step
      if (s=="bind-valkey")  return "BOUND-V";   if (s=="unbind-redis") return "UNBOUND-R"
      if (s=="restart")      return "RESTARTED"; if (s=="verify")       return "VERIFIED"
      if (s=="rollback")     return "ROLLED-BACK"
      if (s ~ /:fail/)       return "FAILED(" s ")";  if (s ~ /:blocked/) return "BLOCKED(" s ")"
      return toupper(s)
    }
    function rank(st) { if (st ~ /^FAILED|^BLOCKED/) return -1; if (st=="ROLLED-BACK") return 0
      if (st=="PENDING") return 1; if (st=="BOUND-V") return 2; if (st=="UNBOUND-R") return 3
      if (st=="RESTARTED") return 4; if (st=="VERIFIED") return 5; return 1 }
    FILENAME==ARGV[1] {                             # ---- pass 1: ledger states (no header)
      if ($2=="") { svc_ev[$1]=$3; svc_ts[$1]=$4; svc_note[$1]=$5; if ($6!="") standby[$1]=$6 }
      else { st[$1 SUBSEP $2]=state_of($3); ts[$1 SUBSEP $2]=$4; note[$1 SUBSEP $2]=$5 }
      if ($4 > last_ts[$1]) { last_ts[$1]=$4; last_app[$1]=$2; last_step[$1]=$3; last_note[$1]=$5 }
      next }
    FNR==1 { next }                                 # ---- pass 2: the plan (waves.tsv header)
    wave!="" && $1!=wave { next }
    { s=$4; a=$9; aname[a]=$8; if (!(s in seen)) { order[++ns]=s; seen[s]=1; plan[s]=$7; disp[s]=$3 " (" substr($4,1,8) ")" }
      apps[s]++; k=s SUBSEP a
      state = (k in st) ? st[k] : "PENDING"
      if (state=="TEAM-ACTION") { team[s]++; total_apps++; teamapps[s]=teamapps[s] (teamapps[s]==""?"":", ") $8; next }
      if (index($12,"hazard") && rank(state) <= 1) hz[s]++
      if (rank(state) >= 4) switched[s]++
      if (state=="VERIFIED") verified[s]++
      if (state=="VERIFIED" && note[k] ~ /bindings only|state STOPPED/) { nr[s]++; nrapp[a]=1; nrapps[s]=nrapps[s] (nrapps[s]==""?"":", ") $8 " (" (note[k] ~ /STOPPED/ ? "STOPPED" : "broken before the wave") ")" }   # rebound, not restarted (nrapp: distinct apps)
      if (rank(state) < 0) failed[s]++
      if (state=="ROLLED-BACK") rolled[s]++
      if (!(s in minrank) || rank(state) < minrank[s]) minrank[s]=rank(state)
      total_apps++ }
    END {
      printf "wave %s   services %d   apps %d   started %s   STOP: %s   lock: %s\n\n", (wave==""?"all":wave), ns, total_apps, started, stop, lock
      printf "%-28s %-12s %-14s %5s %9s %9s %-14s %s\n", "service (guid)","plan","phase","apps","switched","verified","standby-until","last event"
      for (i=1;i<=ns;i++) { s=order[i]
        ev=svc_ev[s]
        if      (ev=="retire")            phase="RETIRED"
        else if (ev=="confirm")           phase="STANDBY"
        else if (ev ~ /create-valkey:fail/) phase="CREATE-FAILED"
        else if (ev ~ /copy-data:fail/)   phase="COPY-FAILED"
        else if (ev ~ /rename-valkey:fail/) phase="RENAME-FAILED"
        else if (ev ~ /rollback-names:fail/) phase="NAMES-STUCK"      # rollback could not put the names back: rollback --service again
        else if (failed[s]>0)             phase="ATTENTION"
        else if (rolled[s]>0 && switched[s]==0) phase="ROLLED-BACK"
        else if (verified[s]==apps[s]-team[s]) phase="VERIFIED"
        else if (switched[s]>0 || minrank[s]>=2) phase="MIGRATING"
        else if (ev=="create-valkey" && svc_note[s] ~ /\(staged/) phase="STAGED"   # provisioned ahead as <name>-valkey-staged
        else if (ev=="create-valkey" || ev=="rename-valkey") phase="READY"
        else                              phase="PENDING"
        sb=(s in standby) ? standby[s] : "-"
        mark=""; if (phase ~ /FAILED|ATTENTION|ROLLED|STUCK/) mark="  !!"
        n=apps[s]-team[s]; ac=(team[s]>0 ? n "+" team[s] : n)
        printf "%-28s %-12s %-14s %5s %9s %9s %-14s %s%s\n", disp[s], plan[s], phase, ac, switched[s]+0 "/" n, (verified[s]+0) "/" n, sb, (s in last_ts ? substr(last_ts[s],12,8) " " (last_app[s]==""?"":(last_app[s] in aname ? aname[last_app[s]] : substr(last_app[s],1,8)) " ") last_step[s] (last_note[s]!=""?" -- " substr(last_note[s],1,40):"") : "-"), mark
      }
      tn=0; for (s in team) tn+=team[s]
      if (tn>0) { printf "\napps shown as N+T: T are team-action (no binding; the team re-points them, the tool does not):\n"
        for (i=1;i<=ns;i++) if (team[order[i]]>0) printf "   %-28s %s\n", disp[order[i]], teamapps[order[i]] }
      nrn=0; for (a in nrapp) nrn++
      if (nrn>0) { printf "\n%d app(s) rebound but NOT restarted (STOPPED or broken before the wave) -- counted as verified (bindings only); on the valkey from their next start, the team restarts them:\n", nrn
        for (i=1;i<=ns;i++) if (nr[order[i]]>0) printf "   %-28s %s\n", disp[order[i]], nrapps[order[i]] }
      hzn=0; for (s in hz) hzn+=hz[s]
      if (hzn>0) printf "\n!! %d hazard app(s) still pending (pinned env per plan) -- preflight checks the live env; clear it before apply\n", hzn
    }' "$RUN/.states.tsv" "$PLAN"
  # per-app detail for services needing attention
  awk -F'\t' 'NR>1 && $2!="" && ($3 ~ /fail|blocked|rollback/) {printf "   %-15s %-15s %-28s %s\n", $1, $2, $3, $5}' "$RUN/.states.tsv" | { IFS= read -r first && { echo; echo "attention:"; echo "$first"; cat; }; }
  rm -f "$RUN/.states.tsv"
  local nsp; nsp=$(namesync_pending)
  [ "$nsp" = 0 ] || { echo; echo "name-sync pending: $nsp instance name(s) not yet set in Blacksmith's Vault -- migrate.sh name-sync --wave N (needs $RUN/vault.conf), or run $RUN/name-sync-wave-N.sh on the broker VM"; }
}
# namesync_pending: renamed instances in the ledger (rename-standby ok -> the Redis guid; rename-valkey ok ->
#   the Valkey guid from the last create-valkey note) whose LAST name-sync event (first word of the note =
#   guid) is not ok -- a rename with no name-sync event at all (crash, or a wave applied before name-sync
#   existed) counts as pending.
namesync_pending(){ [ -s "$LEDGER" ] || { echo 0; return; }
  ledger_lines | jq -rs --arg w "$WAVE" '
    [.[] | select($w=="" or (.wave|tostring)==$w)] as $ev
    | ($ev | map(select(.step=="rename-standby" and .outcome=="ok") | .service)) as $r
    | ($ev | map(select(.step=="rename-valkey" and .outcome=="ok") | .service) | unique
        | map(. as $s | $ev | map(select(.service==$s and .step=="create-valkey" and .outcome=="ok")) | last | .note // ""
              | [scan("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")][0] // empty)) as $v
    | ($ev | map(select(.step=="name-sync")) | group_by(.note|split(" ")[0]) | map(last) | map(select(.outcome=="ok") | .note|split(" ")[0])) as $okset
    | (($r + $v) | unique) - $okset | length'; }


# ============================================================================ cf helpers
CF="${CF_CMD:-cf}"
BOSH_TIMEOUT="${BOSH_TIMEOUT:-180}"   # bound on one bosh listing (the genesis wrapper + director round trip)
if command -v timeout >/dev/null 2>&1; then TMO="timeout 30"   # macOS has no timeout(1)
  # The bosh listing MUST stay in the terminal's foreground process group: `genesis ... bosh` wraps bosh in script(1),
  # which puts the terminal in raw mode, and a process timeout(1) has moved to its own group is STOPPED by the kernel
  # (SIGTTOU) when it does that -- the check sat frozen for 180s in SBX (2026-10-21). --foreground is the documented
  # remedy; a timeout(1) without it (pre-8.13 coreutils) is not used at all rather than used wrongly.
  if timeout --foreground 1 true 2>/dev/null; then TMOB="timeout --foreground $BOSH_TIMEOUT"; else TMOB=""; fi
else TMO=""; TMOB=""; fi
cfcurl(){ $TMO "$CF" curl "$1" 2>/dev/null; }                      # read-only CF API
cf_json_ok(){ printf '%s' "$1" | jq -e 'type=="object" and (has("errors")|not)' >/dev/null 2>&1; }
# cflist <path>: a LIST endpoint; prints the JSON only if it really has .resources -- an error
# document (bad filter, auth) must never be read as "empty list". Returns 1 on API error.
cflist(){ local j; j=$(cfcurl "$1"); printf '%s' "$j" | jq -e 'type=="object" and has("resources")' >/dev/null 2>&1 || return 1; printf '%s' "$j"; }

# wave_rows <N>: the wave's plan rows (TSV, no header). Columns: see cmd_plan header.
wave_rows(){ awk -F'\t' -v w="$1" 'NR>1 && $1==w' "$PLAN"; }
# ledger_done <service_guid> <app_guid|""> <step>: "ts" if the ledger has that step ok, else "".
# Only events AFTER the pair's last rollback count: a rollback resets the pair, so a re-apply
# redoes bind/unbind/restart/verify (service-level steps never have a rollback event).
# The LAST event of that step decides: an ok followed by a later fail of the same step is void
# (provision records `create-valkey fail` when a staged Valkey vanished, then creates again).
ledger_done(){ [ -s "$LEDGER" ] || return 0
  ledger_lines | jq -rs --arg s "$1" --arg a "$2" --arg st "$3" '
    [ .[] | select(.service==$s and .app==$a) ]
    | (map(.step=="rollback") | rindex(true) // -1) as $i
    | .[$i+1:] | map(select(.step==$st)) | (last // empty) | select(.outcome=="ok") | .ts'; }

# ============================================================================ dry-run
# dry-run --wave N: the exact command sequence apply would run, in the rehearsed order:
#   per service: rename-standby, create-valkey (under the ORIGINAL name), copy-data if flagged
#   per app:     bind every wave service, unbind every standby, ONE restart, verify
# Steps already recorded ok in the ledger are marked DONE and skipped by apply (idempotent).
cmd_dryrun(){
  [ -n "$WAVE" ] || { echo "usage: migrate.sh dry-run --wave N [--run dir]"; exit 1; }
  wave0_guard "$WAVE"
  [ -s "$PLAN" ] || { echo "no $PLAN"; exit 1; }
  local rows; rows=$(wave_rows "$WAVE"); [ -n "$rows" ] || { echo "wave $WAVE: no rows in $PLAN"; exit 1; }
  local nsvc napp norg; nsvc=$(printf '%s\n' "$rows" | cut -f4 | sort -u | wc -l | tr -d ' ')
  napp=$(printf '%s\n' "$rows" | cut -f9 | sort -u | wc -l | tr -d ' '); norg=$(printf '%s\n' "$rows" | cut -f10 | sort -u | wc -l | tr -d ' ')
  echo "DRY-RUN wave $WAVE: $nsvc service(s), $napp app(s) (<= $napp restarts: STOPPED and no-binding apps are not restarted), $norg org(s). Nothing is executed."
  echo "rollback row per step -- see DESIGN §3; rollback scope = the whole service."
  echo "every step is a v3 API call by GUID (no 'cf target'): waves run in parallel across orgs/spaces -- DESIGN §1b."
  echo
  # ---- phase A: per service
  # service flags = union over the service's rows of the service-level ones (datastore, cross-space);
  # app-level flags (hazard, windows, idle, multi-bound, no-binding) stay on the app lines.
  printf '%s\n' "$rows" | awk -F'\t' '
    { n=split($12,f,","); for(i=1;i<=n;i++) if (f[i] ~ /^(datastore|cross-space)$/ && !(($4,f[i]) in have)) { have[$4,f[i]]=1; sf[$4]=(sf[$4]==""?"":sf[$4]",") f[i] } }
    !seen[$4]++ { ord[++k]=$4; info[$4]=$3"\t"$5"\t"$6"\t"$7 }
    END { for(i=1;i<=k;i++) print ord[i]"\t"info[ord[i]]"\t"sf[ord[i]] }' | while IFS=$'\t' read -r sg name sorg ssp plan flags; do
    local std="${name}-redis-standby"
    local sg8; sg8=$(printf '%s' "$sg" | cut -c1-8)
    echo "== service $name ($sg8)  plan=$plan  org/space=$sorg/$ssp  flags=[$flags]"
    d=$(ledger_done "$sg" "" rename-standby); echo "   ${d:+DONE $d  }PATCH /v3/service_instances/$sg8  {name:\"$std\"}                       # cf rename-service $name $std   | rollback: rename back (only if abandoning)"
    echo "   ${d:+DONE          }name-sync: safe set secret/$sg8 instance_name=$std  on the broker VM (Blacksmith's copy; via $RUN/vault.conf or name-sync-wave-$WAVE.sh)"
    if [ -n "$(svc_staged "$sg")" ]; then local vk8; vk8=$(svc_note_guid "$sg" | cut -c1-8)
      d=$(ledger_done "$sg" "" rename-valkey); echo "   ${d:+DONE $d  }PATCH /v3/service_instances/$vk8  {name:\"$name\"}                       # cf rename-service $(staged_name "$name") $name  (provisioned ahead)   | rollback: rename back"
      echo "   ${d:+DONE          }assert: GET /v3/service_instances/$vk8 -> name '$name';  name-sync: safe set secret/$vk8 instance_name=$name"
    else
      d=$(ledger_done "$sg" "" create-valkey);  echo "   ${d:+DONE $d  }POST  /v3/service_instances  {managed, name:\"$name\", space:<$name's space>, plan:valkey/$plan} -> job   # cf create-service valkey $plan $name   | rollback: DELETE the new instance"
      echo "   ${d:+DONE          }assert: GET /v3/service_instances?names=$name&space_guids=<space> -> ONE instance, offering valkey, new guid;  GET /v3/service_instances/$sg8 -> name '$std'"
    fi
    case ",$flags," in *,datastore,*) d=$(ledger_done "$sg" "" copy-data); echo "   ${d:+DONE $d  }copy-data $std -> $name  (replication / MIGRATE / DUMP-RESTORE per SESSION-COMMANDS 8c)   # rollback: none needed";; esac
  done
  echo
  # ---- phase B: per app (one restart per app per wave)
  local live=""; cf_json_ok "$(cfcurl "/v3/info")" && live=1 || echo "(cf API not reachable: app state not checked -- a STOPPED app would be rebind-only, no restart)"
  printf '%s\n' "$rows" | awk -F'\t' '!seen[$9]++ {print $9"\t"$8"\t"$10"\t"$11"\t"$12}' | while IFS=$'\t' read -r ag app aorg asp aflags; do
    local ag8; ag8=$(printf '%s' "$ag" | cut -c1-8)
    aflags=$(printf '%s' "$aflags" | tr ',' '\n' | grep -vE '^(datastore|cross-space)$' | paste -sd, -)
    local astate="?"; if [ -n "$live" ]; then local aj; aj=$(cfcurl "/v3/apps/$ag"); cf_json_ok "$aj" && astate=$(printf '%s' "$aj" | jq -r .state) || astate="NOT FOUND"; fi
    local abroken=""; if [ "$astate" = STARTED ]; then local sj; sj=$(cfcurl "/v3/apps/$ag/processes/web/stats")   # some instance not RUNNING now = broken before the wave: rebind only
      cf_json_ok "$sj" && abroken=$(printf '%s' "$sj" | jq -r '"\([.resources[]|select(.state=="RUNNING")]|length)/\(.resources|length)" | if (split("/")|.[0]==.[1]) then empty else . end'); fi
    echo "== app $app ($ag8)  org/space=$aorg/$asp  flags=[$aflags]  state=$astate${abroken:+ ($abroken RUNNING)}"
    case ",$aflags," in *,hazard,*) echo "   !! HAZARD: pinned env present -- preflight refuses until the app team removed it";; esac
    case ",$aflags," in *,no-binding:*) echo "   SKIP  no binding (${aflags##*no-binding:}) -- TEAM ACTION: update env var / UPS / config to the Valkey; nothing for the tool to rebind"; echo; continue;; esac
    # every wave service this app is bound to
    printf '%s\n' "$rows" | awk -F'\t' -v a="$ag" '$9==a {print $4"\t"$3}' | while IFS=$'\t' read -r sg name; do
      d=$(ledger_done "$sg" "$ag" bind-valkey);  echo "   ${d:+DONE $d  }POST   /v3/service_credential_bindings {app:$ag8, service_instance:<valkey $name>} -> job   # cf bind-service $app $name   | rollback: DELETE that binding"
    done
    printf '%s\n' "$rows" | awk -F'\t' -v a="$ag" '$9==a {print $4"\t"$3}' | while IFS=$'\t' read -r sg name; do
      d=$(ledger_done "$sg" "$ag" unbind-redis); echo "   ${d:+DONE $d  }DELETE /v3/service_credential_bindings/<binding $ag8<->$(printf '%s' "$sg" | cut -c1-8)> -> job   # cf unbind-service $app ${name}-redis-standby   | rollback: POST a binding to $(printf '%s' "$sg" | cut -c1-8) again"
    done
    sg1=$(printf '%s\n' "$rows" | awk -F'\t' -v a="$ag" '$9==a {print $4; exit}')
    d=$(ledger_done "$sg1" "$ag" restart)
    case "$astate" in
      STOPPED)   echo "   ${d:+DONE $d  }restart SKIPPED: app is STOPPED -- rebind only, it stays stopped and picks up the Valkey when the team next starts it";;
      "NOT FOUND") echo "   !! app guid $ag8 not found in CF -- plan is stale for this app (preflight FAILs)";;
      *) if [ -n "$abroken" ]; then echo "   ${d:+DONE $d  }restart SKIPPED: app is $abroken RUNNING before the wave -- rebind only; the team restarts it (on the valkey from then)$( [ "${abroken%/*}" != 0 ] && [ -n "$(app_datastore "$ag" "$rows")" ] && printf ' -- !! PARTLY running on a DATASTORE service: apply refuses it (fix or cf stop it first)')"
         else echo "   ${d:+DONE $d  }POST   /v3/apps/$ag8/actions/restart   (>=2 instances: POST /v3/deployments {app:$ag8} = rolling)   # cf restart $app   | rollback: rebind standby + restart"; fi;;
    esac
    d=$(ledger_done "$sg1" "$ag" verify)
    if [ "$astate" = STOPPED ] || [ -n "$abroken" ]; then local still=STOPPED; [ -z "$abroken" ] || still="$abroken RUNNING"
      echo "   ${d:+DONE $d  }verify $app: L1 bindings = valkey only, state still $still (L2/L3 apply when the team starts it)   # fail: auto-rollback the SERVICE"
    else echo "   ${d:+DONE $d  }verify $app: L1 GET /v3/apps/$ag8/processes/web/stats all RUNNING, bindings = valkey only · L2 census on valkey, none on standby · L3 CLIENT LIST/ACL LOG   # fail: auto-rollback the SERVICE"; fi
  done
  echo
  echo "end of wave: services -> STANDBY (grace $(( ${GRACE_DAYS:-14} )) d); no retire."
}

# ============================================================================ preflight
# preflight --wave N: read-only checks; FAIL = apply must not run. Prints the blast radius.
cmd_preflight(){
  [ -n "$WAVE" ] || { echo "usage: migrate.sh preflight --wave N [--run dir]"; exit 1; }
  wave0_guard "$WAVE"
  [ -s "$PLAN" ] || { echo "no $PLAN"; exit 1; }
  local rows; rows=$(wave_rows "$WAVE"); [ -n "$rows" ] || { echo "wave $WAVE: no rows in $PLAN"; exit 1; }
  local fails=0 warns=0
  ok(){ printf 'PASS  %s\n' "$1"; }; fail(){ printf 'FAIL  %s\n' "$1"; fails=$((fails+1)); }; warn(){ printf 'WARN  %s\n' "$1"; warns=$((warns+1)); }
  echo "PREFLIGHT wave $WAVE (run dir: $RUN)"
  # 1 run-dir state
  if [ -s "$RUN/wave-$WAVE.lock" ]; then fail "wave $WAVE lock held: $(cat "$RUN/wave-$WAVE.lock")"; else ok "no lock on wave $WAVE"; fi
  [ -e "$RUN/STOP" ] && fail "STOP file present ($RUN/STOP)" || ok "no STOP file"
  local bad; bad=$(ledger_bad); [ "$bad" = 0 ] && ok "ledger parses ($(grep -c . "$LEDGER" 2>/dev/null || echo 0) lines)" || warn "$bad unparsable ledger line(s)"
  # 2 cf session
  local info; info=$(cfcurl "/v3/info"); if cf_json_ok "$info"; then ok "cf API reachable ($(printf '%s' "$info" | jq -r '.name // "cf"'))"; else fail "cf curl /v3/info failed -- not logged in?"; fi
  # 3 per service
  while IFS=$'\t' read -r sg name sorg ssp plan flags; do
    local j; j=$(cfcurl "/v3/service_instances/$sg")
    if ! cf_json_ok "$j"; then fail "service $name: guid $sg not found"; continue; fi
    local cur st; cur=$(printf '%s' "$j" | jq -r .name); st=$(printf '%s' "$j" | jq -r '.last_operation.state')
    local ren; ren=$(ledger_done "$sg" "" rename-standby)
    if [ -n "$ren" ]; then [ "$cur" = "${name}-redis-standby" ] && ok "service $name: already renamed to standby (ledger agrees)" || fail "service $name: ledger says renamed but CF name is '$cur' (drift)"
    elif [ "$cur" = "${name}-redis-standby" ]; then ok "service $name: already carries the standby name (renamed by a run that died before its ledger line; apply records it)"
    else [ "$cur" = "$name" ] && ok "service $name: name matches guid $(printf '%s' "$sg" | cut -c1-8)" || fail "service $name: guid now named '$cur' (drift -- renamed by hand?)"; fi
    [ "$st" = succeeded ] && ok "service $name: last operation succeeded" || fail "service $name: last_operation=$st"
    # shared instances: CF refuses to rename them (SharedServiceInstanceCannotBeRenamed) and the tool has no sharing flow (NP: 0 cross-space)
    local shj; shj=$(cfcurl "/v3/service_instances/$sg/relationships/shared_spaces")
    if cf_json_ok "$shj" && printf '%s' "$shj" | jq -e 'has("data")' >/dev/null 2>&1; then
      local nsh; nsh=$(printf '%s' "$shj" | jq '.data|length')
      [ "$nsh" = 0 ] && ok "service $name: not shared into other spaces" || fail "service $name: shared into $nsh other space(s) -- CF refuses to rename a shared instance; unshare it or migrate it by hand"
    else fail "service $name: cannot read shared_spaces (API error) -- sharing cannot be ruled out"; fi
    # name collisions in the service's space
    local sp; sp=$(printf '%s' "$j" | jq -r '.relationships.space.data.guid')
    local cre; cre=$(ledger_done "$sg" "" create-valkey)
    local lj stn; stn=$(staged_name "$name")
    # staged Valkey (provision): the ledger's one must still be there under the staged name
    if [ -n "$cre" ] && [ -n "$(svc_staged "$sg")" ]; then
      local vk vj vn vp; vk=$(svc_note_guid "$sg"); vj=$(cfcurl "/v3/service_instances/$vk")
      if ! cf_json_ok "$vj"; then fail "service $name: staged valkey $vk (ledger) not found in CF -- deleted by hand? run: provision --wave $WAVE (records the loss, creates again)"
      else vn=$(printf '%s' "$vj" | jq -r .name); vp=$(printf '%s' "$vj" | jq -r '.relationships.service_plan.data.guid'); local vst; vst=$(printf '%s' "$vj" | jq -r '"\(.last_operation.type) \(.last_operation.state)"')
        if [ "$vn" = "$name" ]; then ok "service $name: staged valkey $(printf '%s' "$vk" | cut -c1-8) already carries '$name' (renamed by a run that died before its ledger line; apply records it)"
        elif [ "$vn" != "$stn" ]; then fail "service $name: staged valkey $vk is named '$vn', expected '$stn' (drift)"
        elif [ "${vst#* }" != succeeded ]; then fail "service $name: staged valkey $vk last_operation=$vst -- not usable; delete it and run provision again"
        elif lj=$(cflist "/v3/service_plans?names=$plan&service_offering_names=valkey&space_guids=$sp&available=true") && [ "$(printf '%s' "$lj" | jq -r '.resources[0].guid // empty')" != "$vp" ]; then fail "service $name: staged valkey $vk has another plan than '$plan'"
        else ok "service $name: staged valkey present ($(printf '%s' "$vk" | cut -c1-8), '$stn')"; fi
      fi
    elif [ -z "$cre" ]; then   # a staged instance the ledger does not know would be orphaned by a day-of create
      if lj=$(cflist "/v3/service_instances?names=$stn&space_guids=$sp"); then
        local og ost; og=$(printf '%s' "$lj" | jq -r '.resources[0].guid // empty'); ost=$(printf '%s' "$lj" | jq -r '.resources[0] | "\(.last_operation.type) \(.last_operation.state)"' 2>/dev/null)
        if [ -z "$og" ]; then :
        elif [ "$ost" = "create failed" ]; then warn "service $name: a FAILED staged create ($og) carries '$stn' -- provision deletes it and creates again"
        else fail "service $name: '$stn' exists ($og, $ost) but the ledger has no create-valkey -- run: provision --wave $WAVE (adopts it); apply alone would create a second Valkey"; fi
      else fail "service $name: API error checking the staged name (cannot rule out an orphan)"; fi
    fi
    if lj=$(cflist "/v3/service_instances?names=${name}-redis-standby&space_guids=$sp"); then
      if [ -z "$ren" ] && [ "$cur" != "${name}-redis-standby" ] && [ "$(printf '%s' "$lj" | jq -r '.resources|length')" != 0 ]; then fail "service $name: '${name}-redis-standby' already exists in the space"; fi
    else fail "service $name: API error checking the standby name (cannot rule out a collision)"; fi
    # the hollow-Valkey gate (review 2026-10-21, defect 5): a Valkey CF calls succeeded may have no BOSH deployment; only
    # provision-check (with BOSH) sees that, so apply needs its line: this Valkey, OK, bosh=present, checked after the create
    if [ -n "$cre" ]; then
      local pcf="$RUN/provision-check.tsv" pcl pvk pres pbosh pts vk8; vk8=$(svc_note_guid "$sg" | cut -c1-8)
      pcl=$(awk -F'\t' -v g="$sg" 'NR>1 && $3==g' "$pcf" 2>/dev/null | tail -1)
      pvk=$(printf '%s' "$pcl" | cut -f4); pres=$(printf '%s' "$pcl" | cut -f11); pbosh=$(printf '%s' "$pcl" | cut -f13); pts=$(printf '%s' "$pcl" | cut -f14)
      if [ -z "$pcl" ]; then fail "service $name: no provision-check line for it -- run: provision-check --wave $WAVE (the hollow-Valkey check; needs BOSH)"
      elif [ "$pres" = RETIRED ]; then ok "service $name: retired (standby deleted) -- nothing to apply for it"
      elif [ "$pvk" != "$(svc_note_guid "$sg")" ]; then fail "service $name: provision-check line is for another valkey (${pvk:0:8}, ledger has $vk8) -- run: provision-check --wave $WAVE"
      elif [ "$pres" != OK ]; then fail "service $name: provision-check said $pres -- fix it, then provision-check --wave $WAVE again"
      elif [ "$pbosh" != present ]; then fail "service $name: provision-check did not see a BOSH deployment for valkey $vk8 (bosh=$pbosh) -- run provision-check with BOSH (no --no-bosh)"
      elif [ -z "$pts" ] || [[ "$pts" < "$cre" ]]; then fail "service $name: provision-check (${pts:-no timestamp}) is older than the valkey's create ($cre) -- run: provision-check --wave $WAVE again"
      else ok "service $name: provision-check OK, BOSH deployment present ($pts)"; fi
    else warn "service $name: no valkey yet (apply creates it today) -- no provision-check possible ahead; a hollow one shows as a failed bind"; fi
    if [ -z "$cre" ]; then
      if lj=$(cflist "/v3/service_instances?names=$name&space_guids=$sp"); then
        local vk vkst; vk=$(printf '%s' "$lj" | jq -r '.resources[] | select(.guid!="'"$sg"'") | .guid' | head -1)
        vkst=$(printf '%s' "$lj" | jq -r '.resources[] | select(.guid!="'"$sg"'") | "\(.last_operation.type) \(.last_operation.state)"' | head -1)
        if [ -n "$vk" ]; then
          case "$vkst" in "create failed") warn "service $name: a FAILED create ($vk) still carries the name -- apply deletes it and creates again";;
            *) fail "service $name: another instance already carries the name (guid $vk, $vkst) -- create would collide";; esac
        fi
      else fail "service $name: API error checking the service name (cannot rule out a collision)"; fi
    fi
    # plan visible in that space (classic plan expected)
    if lj=$(cflist "/v3/service_plans?names=$plan&service_offering_names=valkey&space_guids=$sp&available=true"); then
      [ "$(printf '%s' "$lj" | jq -r '.resources|length')" != 0 ] && ok "service $name: valkey plan '$plan' available in space" || fail "service $name: valkey plan '$plan' not available in space (marketplace/visibility)"
    else fail "service $name: API error checking plan '$plan'"; fi
    case "$plan" in *secure*) warn "service $name: plan '$plan' looks like a SECURE (dynamic-credential) plan -- intended?";; esac
  done < <(printf '%s\n' "$rows" | awk -F'\t' '!seen[$4]++ {print $4"\t"$3"\t"$5"\t"$6"\t"$7"\t"$12}')
  # 3b Blacksmith's copy of the names (name-check; ledger only -- no safe call here, nothing new can die before the verdict).
  #    WARN, never FAIL: the broker's name is cosmetic, and apply's name-sync seeds an unset one with the standby name anyway.
  local ncn=0 ncf=0 ncm=0 ncl
  while IFS=$'\t' read -r sg name; do ncn=$((ncn+1)); ncl=$(namecheck_last "$sg")
    case "$ncl" in "") ncm=$((ncm+1));; ok*) ;; *) ncf=$((ncf+1)); warn "service $name: Blacksmith's copy of the name: ${ncl#*	}";; esac
  done < <(printf '%s\n' "$rows" | awk -F'\t' '!seen[$4]++ {print $4"\t"$3}')
  if [ "$ncm" = "$ncn" ]; then warn "name-check: none of the $ncn services checked in Blacksmith's Vault (run: name-check --fix --wave $WAVE; an unset name shows as no name in the broker UI -- not blocking)"
  elif [ "$ncm" != 0 ]; then warn "name-check: $ncm of $ncn services never checked (run: name-check --fix --wave $WAVE)"
  elif [ "$ncf" = 0 ]; then ok "name-check: all $ncn services' names present in Blacksmith's Vault"; fi
  # 4 per app
  while IFS=$'\t' read -r ag app aflags; do
    case ",$aflags," in *,no-binding:*) ok "app $app: no binding (${aflags##*no-binding:}) -- team action, tool will skip"; continue;; esac
    local a; a=$(cfcurl "/v3/apps/$ag")
    if ! cf_json_ok "$a"; then fail "app $app: guid $ag not found"; continue; fi
    local state; state=$(printf '%s' "$a" | jq -r .state)
    local mid; mid=$(app_mid "$ag")
    if [ "$state" = STARTED ]; then ok "app $app: STARTED"
    elif [ "$state" = STOPPED ]; then warn "app $app: STOPPED -- rebind only, no restart; it picks up the Valkey when the team starts it"
    else warn "app $app: state $state"; fi
    if [ "$state" = STARTED ]; then
      local stats; stats=$(cfcurl "/v3/apps/$ag/processes/web/stats")
      if cf_json_ok "$stats"; then
        local n r; n=$(printf '%s' "$stats" | jq -r '.resources|length'); r=$(printf '%s' "$stats" | jq -r '[.resources[]|select(.state=="RUNNING")]|length')
        if [ "$n" = "$r" ]; then ok "app $app: $r/$n instance(s) running"
        elif [ -n "$mid" ]; then warn "app $app: only $r/$n running but MID-MIGRATION (ledger: $mid) -- apply resumes it (or: rollback --app)"
        elif [ "$r" != 0 ] && [ -n "$(app_datastore "$ag" "$rows")" ]; then fail "app $app: only $r/$n instances running on a datastore service -- fix or 'cf stop' it before the wave (left unrestarted, its live instance would keep writing to the standby redis)"
        else warn "app $app: $r/$n RUNNING before the wave -- rebind only, no restart; the team restarts it (on the valkey from then)"; fi
      else warn "app $app: no web process stats"; fi
    fi
    case ",$aflags," in *,hazard,*)
      local envj; envj=$(cfcurl "/v3/apps/$ag/environment_variables")
      if ! { cf_json_ok "$envj" && printf '%s' "$envj" | jq -e 'has("var")' >/dev/null 2>&1; }; then
        fail "app $app: cannot read environment variables (API error / role lacks access) -- hazard cannot be ruled out"
      elif printf '%s' "$envj" | jq -r '.var|to_entries[]|"\(.key)=\(.value)"' 2>/dev/null | grep -qiE '(REDIS|VALKEY)[_A-Z0-9]*(HOST|URL|URI|ADDR|ENDPOINT)|redis://'; then
        fail "app $app: HAZARD -- pinned redis env var still present; the team must remove it first"
      else ok "app $app: hazard flag but no pinned env var found now (fixed)"; fi;;
    esac
  done < <(printf '%s\n' "$rows" | awk -F'\t' '!seen[$9]++ {print $9"\t"$8"\t"$12}')
  # 5 blast radius -- IPs are needed only for Valkeys not yet created (provisioned/staged ones already hold theirs)
  local nsvc napp norg nsil nhz ncreate=0 s_; nsvc=$(printf '%s\n' "$rows" | cut -f4 | sort -u | wc -l | tr -d ' '); napp=$(printf '%s\n' "$rows" | cut -f9 | sort -u | wc -l | tr -d ' ')
  norg=$(printf '%s\n' "$rows" | cut -f10 | sort -u | wc -l | tr -d ' '); nhz=$(printf '%s\n' "$rows" | awk -F'\t' '$12 ~ /hazard/' | wc -l | tr -d ' ')
  for s_ in $(printf '%s\n' "$rows" | cut -f4 | sort -u); do [ -n "$(ledger_done "$s_" "" create-valkey)" ] || ncreate=$((ncreate+1)); done
  echo
  echo "BLAST RADIUS wave $WAVE: $nsvc service(s) -> $ncreate Valkey(s) still to create (IPs needed: $ncreate; $((nsvc-ncreate)) already created/staged), $napp app restart(s), $norg org(s); hazards in wave: $nhz"
  nsvc=$ncreate
  local fsrc=""
  if [ -z "${FREE_IPS:-}" ] && [ -s "$RUN/free-ips.txt" ]; then   # written by migrate/free-ips.sh
    local fn fts fep age since
    fn=$(sed -n 's/^free_ips=\([0-9][0-9]*\) .*/\1/p' "$RUN/free-ips.txt"); fts=$(sed -n 's/.* ts=\([0-9T:Z-]*\).*/\1/p' "$RUN/free-ips.txt")
    fep=$(date -u -d "$fts" +%s 2>/dev/null || date -u -j -f %Y-%m-%dT%H:%M:%SZ "$fts" +%s 2>/dev/null || true)
    if [ -z "$fn" ] || [ -z "$fts" ] || [ -z "$fep" ]; then fail "free-ips.txt is unreadable ($(head -c 80 "$RUN/free-ips.txt")) -- re-run free-ips.sh or pass --free-ips"
    else
      age=$(( ( $(date +%s) - fep ) / 3600 ))
      # Valkeys created since the snapshot took IPs out of that number
      since=$(ledger_lines | jq -r --arg t "$fts" 'select(.step=="create-valkey" and .outcome=="ok" and .app=="" and .ts > $t) | .service' | sort -u | wc -l | tr -d ' ')
      FREE_IPS=$(( fn - since )); fsrc=" (free-ips.txt ${age}h old: $fn, minus $since created since)"
      [ "$age" -ge 24 ] && warn "free-ips.txt is ${age}h old -- re-run free-ips.sh (the network is shared with CF growth)"
    fi
  fi
  [ -n "${FREE_IPS:-}" ] && { [ "$FREE_IPS" -ge "$nsvc" ] && ok "IP headroom: $FREE_IPS free >= $nsvc needed$fsrc" || fail "IP headroom: $FREE_IPS free < $nsvc needed$fsrc"; } || warn "IP headroom not checked (pass --free-ips N from the blacksmith pool / cloud-config)"
  echo
  if [ "$fails" -gt 0 ]; then echo "PREFLIGHT: $fails FAIL, $warns WARN -- do not apply"; exit 1; else echo "PREFLIGHT: OK ($warns WARN)"; fi
}

# ---- project summary: per wave + totals, percentages; also writes derived snapshots ------------
cmd_summary(){
  [ -s "$PLAN" ] || { echo "no $PLAN -- run: migrate.sh plan <merged_report.csv>"; exit 1; }
  local bad; bad=$(ledger_bad); mkdir -p "$RUN/status"
  WAVE="" ledger_states > "$RUN/.states.tsv"
  printf 'wave\tservice\tapp\tstate\tnote\n' > "$RUN/status/failed.tsv"; printf 'wave\tservice\tapp\tstate\n' > "$RUN/status/migrated.tsv"
  awk -F'\t' -v OFS='\t' -v bad="$bad" -v sdir="$RUN/status" -v now="$(date -u +%FT%TZ)" '
    function rank(st) { if (st ~ /fail|blocked/) return -1; if (st=="rollback") return 0
      if (st=="bind-valkey") return 2; if (st=="unbind-redis") return 3; if (st=="restart") return 4; if (st=="verify") return 5; return 1 }
    function pct(a,b) { return b ? sprintf("%3d%%", a*100/b) : "  -" }
    FILENAME==ARGV[1] { if ($2=="") svc_ev[$1]=$3; else { st[$1 SUBSEP $2]=$3; note[$1 SUBSEP $2]=$5 }; next }
    FNR==1 { next }
    { w=$1; s=$4; a=$9; if (!(w in seenw)) { worder[++nw]=w; seenw[w]=1 }
      if (!(s in seens)) { seens[s]=1; wsvc[w]++; ev=svc_ev[s]
        if (ev ~ /^(create-valkey|rename-valkey|copy-data|confirm|retire)$/ || ev ~ /^copy-data:/) wcreated[w]++
        if (ev ~ /create-valkey:fail/) wcfail[w]++
        if (ev=="confirm") wstandby[w]++
        if (ev=="retire")  wretired[w]++ }
      k=s SUBSEP a; state=(k in st)?st[k]:"pending"
      if (state=="team-action") { wteam[w]++; print w, $3, $8, state, note[k] > (sdir "/wave-" w ".tsv"); next }   # handed to the team: not a tool connection
      wconn[w]++; r=rank(state)
      if (r>=4) wmig[w]++;  if (r==5) wver[w]++;  if (r<0) { wfail[w]++; print w, s, a, state, note[k] >> (sdir "/failed.tsv") }
      if (r==0) wrb[w]++;   if (r==1) wpend[w]++;  if (r==2 || r==3) wprog[w]++
      if (r>=4) print w, $3, $8, state >> (sdir "/migrated.tsv")
      print w, $3, $8, state, note[k] > (sdir "/wave-" w ".tsv") }
    END {
      for (i=2;i<=nw;i++){ v=worder[i]; j=i-1; while (j>0 && worder[j]+0 > v+0) { worder[j+1]=worder[j]; j-- } worder[j+1]=v }   # by wave number (0 first), not by first appearance in the plan
      print "generated " now "  (ledger lines skipped as unparsable: " bad ")" > (sdir "/summary.tsv")
      print "wave\tservices\tcreated\tcreate_fail\tstandby\tretired\tconnections\tmigrated\tverified\tfailed\trolled_back\tin_progress\tpending\tteam" > (sdir "/summary.tsv")
      printf "%-5s %8s %8s %7s %7s %7s | %11s %14s %14s %7s %11s %8s %7s %5s\n", "wave","services","created","c-fail","standby","retired","connections","migrated","verified","failed","rolled-back","in-prog","pending","team"
      for (i=1;i<=nw;i++) { w=worder[i]
        printf "%-5s %8d %8d %7d %7d %7d | %11d %9d %4s %9d %4s %7d %11d %8d %7d %5d\n", w, wsvc[w], wcreated[w]+0, wcfail[w]+0, wstandby[w]+0, wretired[w]+0, wconn[w]+0, wmig[w]+0, pct(wmig[w],wconn[w]), wver[w]+0, pct(wver[w],wconn[w]), wfail[w]+0, wrb[w]+0, wprog[w]+0, wpend[w]+0, wteam[w]+0
        printf "%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\n", w, wsvc[w], wcreated[w]+0, wcfail[w]+0, wstandby[w]+0, wretired[w]+0, wconn[w]+0, wmig[w]+0, wver[w]+0, wfail[w]+0, wrb[w]+0, wprog[w]+0, wpend[w]+0, wteam[w]+0 > (sdir "/summary.tsv")
        T[1]+=wsvc[w]; T[2]+=wcreated[w]; T[3]+=wcfail[w]; T[4]+=wstandby[w]; T[5]+=wretired[w]; T[6]+=wconn[w]; T[7]+=wmig[w]; T[8]+=wver[w]; T[9]+=wfail[w]; T[10]+=wrb[w]; T[11]+=wpend[w]; T[12]+=wprog[w]; T[13]+=wteam[w] }
      printf "%-5s %8d %8d %7d %7d %7d | %11d %9d %4s %9d %4s %7d %11d %8d %7d %5d\n", "TOTAL", T[1],T[2],T[3],T[4],T[5],T[6],T[7],pct(T[7],T[6]),T[8],pct(T[8],T[6]),T[9],T[10],T[12],T[11],T[13]
      printf "TOTAL\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\n", T[1],T[2],T[3],T[4],T[5],T[6],T[7],T[8],T[9],T[10],T[12],T[11],T[13] > (sdir "/summary.tsv")
      n=40; f=T[6]?int(n*T[8]/T[6]):0; bar=""; for (j=0;j<n;j++) bar=bar (j<f?"#":".")
      printf "\nverified  [%s] %s of %d tool connections (+%d handed to teams)   |  services retired %d/%d\n", bar, pct(T[8],T[6]), T[6], T[13], T[5], T[1]
      if (T[9]>0) printf "!! %d connection(s) failed/blocked -- see status/failed.tsv or: migrate.sh status --wave N\n", T[9]
      if (bad>0)  printf "!! %d ledger line(s) unparsable (crash mid-write?) -- skipped; check the tail of ledger.jsonl\n", bad
    }' "$RUN/.states.tsv" "$PLAN"
  rm -f "$RUN/.states.tsv"
}


# ============================================================================ apply
# apply --wave N | --waves A-B  [--service <name|guid-prefix>] [--yes] [--force] [--no-rolling]
#   Executes the wave exactly as dry-run prints it, by GUID over the v3 API (DESIGN §1b), driven
#   by the ledger (every step recorded; steps already ok are skipped => resumable). A range is a
#   LANE: waves run back-to-back; a stopped wave ends the lane. Per-wave lock; STOP file and Ctrl-C
#   stop at the next step boundary (the current step always completes and is recorded).
#   Services phase: rename (+name-sync) -> staged Valkey renamed to <name> (+name-sync), else create
#   (all creates issued, then waited) -> copy-data (datastore).
#   Apps phase, ONE app at a time: bind every wave service -> unbind every standby -> one restart
#   (STOPPED app: none) -> verify L1. verify/bind/unbind failure => auto-rollback of the SERVICE
#   (every app of it), wave continues; 3 failures in a row => the wave stops.
#   Hooks (optional, in the run dir): copy-data.sh <standby_guid> <valkey_guid> <name>
#                                     verify-hook.sh <app_guid> <app_name>   (exit 0 = healthy)
OP="${MIGRATE_OP:-${USER:-operator}}"
JOB_POLL="${JOB_POLL:-5}"; CREATE_TIMEOUT="${CREATE_TIMEOUT:-1500}"; BIND_TIMEOUT="${BIND_TIMEOUT:-300}"
ACCEPT_TIMEOUT="${ACCEPT_TIMEOUT:-120}"   # a create's last_operation must leave 'initial' (the broker answered) before the next is issued
INFLIGHT_TIMEOUT="${INFLIGHT_TIMEOUT:-$CREATE_TIMEOUT}"   # --max-inflight: how long the next create may wait for the count to drop before the run stops issuing
RESTART_TIMEOUT="${RESTART_TIMEOUT:-300}"; SOAK="${SOAK:-30}"; BREAKER="${BREAKER:-3}"
now(){ date -u +%FT%TZ; }
ledger_add(){ # wave service app step outcome ms note
  jq -nc --arg ts "$(now)" --argjson w "$1" --arg s "$2" --arg a "$3" --arg st "$4" --arg o "$5" --argjson ms "${6:-0}" --arg op "$OP" --arg n "${7:-}" \
    '{ts:$ts,wave:$w,service:$s,app:$a,step:$st,outcome:$o,ms:$ms,op:$op,note:$n}' >> "$LEDGER"
}
cmdlog(){ printf '%s\t%s\t%s\t%s\n' "$(now)" "$1" "$2" "$3" >> "$RUN/commands.log"; }
say(){ printf '%s  %s\n' "$(date -u +%H:%M:%S)" "$*"; }
# have_tty: an operator can answer a prompt. Tested on /dev/tty, not fd 0, because prompts also
# sit inside `while read ... done < <(...)` loops where fd 0 is the loop's input.
have_tty(){ { : </dev/tty; } 2>/dev/null; }
# ask: one line typed at the terminal, on stdout -- ALWAYS called as a=$(ask), never bare. The $(...) subshell is the
# point: a subshell resets trapped signals to their default, so Ctrl-C ends the question (rc 130, empty answer),
# whereas in the main shell with apply's flag trap installed bash restarts a terminal read after the handler --
# one trap line per Ctrl-C and the question never ended (SBX 2026-10-22). The caller reads any answer but the
# expected word as "no"; the main shell's trap still runs once the subshell is gone and sets STOP_REQ, so a
# Ctrl-C at the copy-data question also halts the wave at its next step boundary, like any Ctrl-C.
ask(){ local a; read -r a </dev/tty || return 1; printf '%s' "$a"; }
# cf invocations ignore SIGINT so that Ctrl-C never kills a request mid-flight: the trap in
# apply only sets a flag, and the step that is running completes and is recorded.
cfx(){ ( trap '' INT; exec $TMO "$CF" curl "$@" ); }
# cfreq METHOD PATH [BODY] -> R_STATUS R_BODY R_JOB(/v3/jobs/.. from Location) R_ERR. 0 on 2xx.
# An error document is an error even with a 2xx-looking shape; no status at all is an error.
cfreq(){
  local m="$1" p="$2" b="${3:-}" out
  if [ -n "$b" ]; then out=$(cfx "$p" -i -X "$m" -H "Content-Type: application/json" -d "$b" 2>/dev/null)
  else out=$(cfx "$p" -i -X "$m" 2>/dev/null); fi
  out=$(printf '%s\n' "$out" | tr -d '\r')
  R_STATUS=$(printf '%s\n' "$out" | awk '$1 ~ /^HTTP\// {s=$2} END{print s}')
  R_JOB=$(printf '%s\n' "$out" | awk 'tolower($1)=="location:" {sub(/.*\/v3\//,"/v3/",$2); print $2; exit}')
  R_BODY=$(printf '%s\n' "$out" | awk 'h==0 && /^$/ {h=1; next} h==1')
  cmdlog "$m" "$p" "${R_STATUS:-none}"
  R_ERR=""
  [ -z "$R_STATUS" ] && { R_ERR="no HTTP status from cf curl (not logged in? timeout?)"; return 1; }
  local e; e=$(printf '%s' "$R_BODY" | jq -r 'if type=="object" and has("errors") then [.errors[]|"\(.title): \(.detail)"]|join("; ") else empty end' 2>/dev/null)
  [ -n "$e" ] && { R_ERR="HTTP $R_STATUS -- $e"; return 1; }
  case "$R_STATUS" in 2*) return 0;; *) R_ERR="HTTP $R_STATUS"; return 1;; esac
}
# job_wait /v3/jobs/<g> <timeout_s> -> 0 COMPLETE | 1 FAILED/unreadable (R_ERR) | 2 timeout
job_wait(){
  local j="$1" t="$2" start st js bad=0; start=$(date +%s)
  while :; do
    js=$(cfx "$j" 2>/dev/null); st=$(printf '%s' "$js" | jq -r '.state // empty' 2>/dev/null)
    case "$st" in
      COMPLETE) return 0;;
      FAILED) R_ERR=$(printf '%s' "$js" | jq -r '[.errors[]?|"\(.title): \(.detail)"]|join("; ")'); [ -z "$R_ERR" ] && R_ERR="job FAILED (no detail)"; return 1;;
      PROCESSING|POLLING) bad=0;;
      *) bad=$((bad+1)); [ "$bad" -ge 3 ] && { R_ERR="job $j unreadable 3x: $(printf '%s' "$js" | jq -r '.errors[0].detail // "no JSON"' 2>/dev/null)"; return 1; };;
    esac
    [ $(( $(date +%s) - start )) -ge "$t" ] && { R_ERR="job $j still '$st' after ${t}s"; return 2; }
    sleep "$JOB_POLL"
  done
}
# binding_guid <app> <si> -> guid of the app binding, "" if none; "ERR" on API error
# binding_guid <app> <si> [any] -> guid of the app's binding to the instance; "" if none, ERR on API error. A binding
#   whose last operation FAILED (CF keeps the record, e.g. a bind the broker refused) is not a binding -- unless
#   <any> is given (rollback: it must be deleted too).
binding_guid(){ local lj; lj=$(cflist "/v3/service_credential_bindings?type=app&app_guids=$1&service_instance_guids=$2") || { echo ERR; return; }
  printf '%s' "$lj" | jq -r --arg any "${3:-}" '[.resources[] | select($any!="" or ((.last_operation.state // "succeeded") != "failed"))] | .[0].guid // empty'; }
# binding_ready <app> <si> -> one line: "ok <guid>" (a SUCCEEDED binding) | "none" | "corpse <guid>" (the record of a
#   bind that FAILED: CF keeps it and refuses a second binding for the pair until it is deleted) | "ERR <why>" (API) |
#   "WAIT <why>" (still in progress past BIND_TIMEOUT: nothing is wrong with the service, the caller leaves the app as it is).
#   A binding still 'in progress' / 'initial' (the bind of a killed run) is WAITED for, up to BIND_TIMEOUT, never
#   adopted: adopted, a bind that then fails leaves the app with no store after the unbind + restart (review 2026-10-21).
binding_ready(){
  local ag="$1" si="$2" lj row g s start said=""; start=$(date +%s)
  while :; do
    lj=$(cflist "/v3/service_credential_bindings?type=app&app_guids=$ag&service_instance_guids=$si") || { echo "ERR API error listing bindings"; return; }
    row=$(printf '%s' "$lj" | jq -r '.resources[0] | select(.!=null) | "\(.guid) \(.last_operation.state // "succeeded")"' 2>/dev/null)
    [ -n "$row" ] || { echo none; return; }
    g="${row%% *}"; s="${row#* }"
    case "$s" in succeeded) echo "ok $g"; return;; failed) echo "corpse $g"; return;; esac
    [ $(( $(date +%s) - start )) -ge "$BIND_TIMEOUT" ] && { echo "WAIT binding $g still '$s' after ${BIND_TIMEOUT}s (a bind of an earlier run? wait, then run again)"; return; }
    [ -n "$said" ] || say "   binding ${g:0:8} is '$s' (a bind of an earlier run?) -- waiting for it, not adopting it" >&2; said=1; sleep "$JOB_POLL"
  done
}
# app_stats <app> -> "running/total" ; "ERR" on API error
app_stats(){ local j; j=$(cfx "/v3/apps/$1/processes/web/stats" 2>/dev/null); cf_json_ok "$j" || { echo ERR; return; }
  printf '%s' "$j" | jq -r '"\([.resources[]|select(.state=="RUNNING")]|length)/\(.resources|length)"'; }
wait_running(){ # wait_running <app> <timeout> -> 0 when all instances RUNNING
  local start s; start=$(date +%s)
  while :; do s=$(app_stats "$1"); case "$s" in ERR) ;; */*) [ "${s%/*}" = "${s#*/}" ] && [ "${s%/*}" != 0 ] && return 0;; esac
    [ $(( $(date +%s) - start )) -ge "$2" ] && { R_ERR="instances $s after $2s"; return 1; }; sleep "$JOB_POLL"; done
}
halt_check(){ [ -e "$RUN/STOP" ] && { say "!! STOP file present ($RUN/STOP) -- halting at this step boundary"; return 1; }
  [ "${STOP_REQ:-0}" = 1 ] && { say "!! Ctrl-C -- halting at this step boundary"; return 1; }; return 0; }
wave_lock(){ local f="$RUN/wave-$1.lock"
  if ( set -o noclobber; printf '%s %s pid %s\n' "$OP" "$(now)" "$$" > "$f" ) 2>/dev/null; then LOCKF="$f"; return 0; fi
  echo "!! wave $1 is being applied by: $(cat "$f") -- refusing. Remove $f only if that process is dead."; return 1; }
wave_unlock(){ [ -n "${LOCKF:-}" ] && rm -f "$LOCKF"; LOCKF=""; }
svc_note_guid(){ ledger_lines | jq -r --arg s "$1" 'select(.service==$s and .app=="" and .step=="create-valkey" and .outcome=="ok") | .note' | tail -1 | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1; }
app_last(){ # app_last <svc> <app> -> last step[:outcome] for the pair ("" if none)
  ledger_lines | jq -r --arg s "$1" --arg a "$2" 'select(.service==$s and .app==$a) | if .outcome=="ok" then .step else .step+":"+.outcome end' | tail -1; }
restarted_since_rollback_ok(){ # <svc> <app> -> "true" when, among the pair's events BEFORE its last line, the app was (or failed
  # to be) restarted (restart / verify step) after the last rollback OK -- its process holds the Valkey env (a crash-restart
  # keeps the env of the last start). A rollback FAIL in between does not reset this: it undid nothing (review 2026-10-21).
  ledger_lines | jq -rs --arg s "$1" --arg a "$2" '[.[]|select(.service==$s and .app==$a)] | .[:-1]
    | (map(.step=="rollback" and .outcome=="ok")|rindex(true)) as $i | .[(if $i==null then 0 else $i+1 end):] | any(.step=="restart" or .step=="verify")'; }
rollback_skipped_restart(){ # <svc> <app>, pair's last line is rollback ok: "true" when that rollback did NOT restart the app
  # although the app had been (or failed to be) restarted onto the Valkey since the successful rollback before it -- its
  # process still runs on the Valkey env. The note is "cause: <why>; <did>".
  local did; did=$(ledger_lines | jq -rs --arg s "$1" --arg a "$2" '[.[]|select(.service==$s and .app==$a)] | .[-1].note|split("; ")|last|test("(^|\\+ )restart$")')   # "+ no restart (broken before …)" is not a restart
  if [ "$did" = true ]; then echo false; else restarted_since_rollback_ok "$1" "$2"; fi; }
# ---- an app broken BEFORE its wave (lab 2026-10-22): some instance not RUNNING, no step taken yet -- handled like a
#   STOPPED app: rebound, NOT restarted (a crash-restart keeps the env of the last start, so nothing changes for it
#   until the team restarts it; then it comes up on the Valkey), verified on bindings only. Never "skip the app": it
#   would stay bound to a Redis that is renamed now and retired later. One exception: PARTLY running on a datastore
#   service -- its live instance would keep writing to the standby Redis -- refused (fix or cf stop it first).
# app_broken_before <svc> <app> -> "r/n" when this wave already took that decision (the pair's last restart line
#   since its last rollback OK is "skipped: app was r/n RUNNING before the wave"), else "". Used by rollback: a rollback
#   FAIL in between undid nothing (same window as restarted_since_rollback_ok), so the retry must not restart the app
#   (review 2026-10-22 finding 1).
app_broken_before(){ [ -s "$LEDGER" ] || return 0
  ledger_lines | jq -rs --arg s "$1" --arg a "$2" '[ .[] | select(.service==$s and .app==$a) ]
    | (map(.step=="rollback" and .outcome=="ok") | rindex(true) // -1) as $i | .[$i+1:] | map(select(.step=="restart")) | (last // empty)
    | select(.outcome=="ok" and (.note|startswith("skipped: app was "))) | .note | capture("was (?<x>[0-9]+/[0-9]+) RUNNING") | .x'; }
# restart_kind <svc> <app> -> what the pair's last restart line since its last rollback line (ledger_done window, as
#   apply redoes steps) says: "broken r/n" (skipped: broken before the wave) | "stopped" (skipped: STOPPED) | "real"
#   (the tool restarted the app: its process holds the valkey env) | "" (none). Apply's resume rule is decided over
#   ALL wave services of the app (review 2026-10-22 finding 2: a multi-bound app restarted by a neighbour's rollback).
restart_kind(){ [ -s "$LEDGER" ] || return 0
  ledger_lines | jq -rs --arg s "$1" --arg a "$2" '[ .[] | select(.service==$s and .app==$a) ]
    | (map(.step=="rollback") | rindex(true) // -1) as $i | .[$i+1:] | map(select(.step=="restart" and .outcome=="ok")) | (last // empty) | .note
    | if startswith("skipped: app was ") then "broken " + (capture("was (?<x>[0-9]+/[0-9]+) RUNNING").x) elif startswith("skipped:") then "stopped" else "real" end'; }
# rollback_restarted <svc> <app> -> "true" when the pair's last rollback OK restarted the app (its did segment ends in
#   "restart": the note is "cause: <why>; <did>", <did> never contains "; ")
rollback_restarted(){ ledger_lines | jq -rs --arg s "$1" --arg a "$2" '[ .[] | select(.service==$s and .app==$a and .step=="rollback" and .outcome=="ok") ] | (last // empty) | .note | split("; ") | last | test("(^|\\+ )restart$")'; }
app_datastore(){ printf '%s\n' "$2" | awk -F'\t' -v a="$1" '$9==a && $12 ~ /(^|,)datastore(,|$)/ {f=1} END {print (f ? "datastore" : "")}'; }   # app_datastore <app> <rows>: one of its wave services is a datastore
# rollback_note_broken <svc> <app> -> "true" when the pair's last line (a rollback ok) skipped the restart because the app was
#   broken before the wave -- tested on the did segment and its marker, never on the whole note (the operator's --reason is in it)
rollback_note_broken(){ ledger_lines | jq -rs --arg s "$1" --arg a "$2" '[.[]|select(.service==$s and .app==$a)] | .[-1].note | split("; ") | last | test("no restart \\[broken-before")'; }
app_mid(){ # app_mid <app> -> the app's last step:outcome in THIS wave when a migration step is under way, "" when none / verified / rolled back / team-action
  [ -s "$LEDGER" ] || return 0; local m; m=$(ledger_lines | jq -r --arg a "$1" --arg w "$WAVE" 'select(.app==$a and (.wave|tostring)==$w) | .step+":"+.outcome' | tail -1)
  case "$m" in ""|verify:ok|rollback:ok|team-action:ok) ;; *) printf '%s' "$m";; esac; }

# ---- staged Valkeys (provision, DESIGN §6c): created days ahead as <name>-valkey-staged, renamed to
# <name> by apply right after the Redis took the standby name. The ledger note of a staged create
# carries "(staged"; rename-valkey ok ends the staged state.
staged_name(){ printf '%s-valkey-staged' "$1"; }
svc_staged(){ [ -s "$LEDGER" ] || return 0   # "1" while the last create-valkey/rename-valkey ok is a staged create, or a rollback undid the rename (rename-valkey undone)
  ledger_lines | jq -rs --arg s "$1" '[.[] | select(.service==$s and .app=="" and ((.outcome=="ok" and (.step=="create-valkey" or .step=="rename-valkey")) or (.step=="rename-valkey" and .outcome=="undone")))] | last
    | if . != null and ((.step=="create-valkey" and (.note|test("\\(staged"))) or .outcome=="undone") then "1" else "" end'; }
wave_list(){ if [ -n "${WAVES:-}" ]; then seq "${WAVES%-*}" "${WAVES#*-}" | paste -sd' ' -; else printf '%s' "$WAVE"; fi; }

# ---- Blacksmith's own copy of the instance name (DESIGN §6d). A CF rename never reaches the broker, so
# after each rename the tool sets instance_name in Blacksmith's Vault (secret/<guid>, on the broker VM)
# through SAFE_RUN from runs/<env>/vault.conf -- e.g. SAFE_RUN="genesis @sbx-us:blacksmith bosh ssh blacksmith/0 -c"
# -- and reads it back: the read-back is the check, not the exit code. Without vault.conf the event is
# 'skipped' and the command waits in runs/<env>/name-sync-wave-N.sh for a run inside `genesis @env:blacksmith ssh`.
# Never fatal: the broker's copy is cosmetic (UI / listings), CF is the system of record for the name.
safe_run_cmd(){ [ -s "$RUN/vault.conf" ] || return 1; local v; v=$(sed -n 's/^SAFE_RUN=//p' "$RUN/vault.conf" | tail -1 | sed "s/^[\"']\(.*\)[\"']\$/\1/"); [ -n "$v" ] || return 1; printf '%s' "$v"; }
safe_esc(){ printf '%s' "$1" | sed 's/[\\"$`]/\\&/g'; }
safe_out_value(){ tr -d '\r' | sed 's/^[^|]*| //' | grep -xF -- "$1" | head -1; }   # bosh ssh -c prefixes lines with "<instance>: stdout | "
SAFE_TIMEOUT="${SAFE_TIMEOUT:-180}"; if command -v timeout >/dev/null 2>&1; then TMOS="timeout $SAFE_TIMEOUT"; else TMOS=""; fi
safe_x(){ ( trap '' INT; exec $TMOS $1 "$2" ) 2>&1; }   # safe_x <SAFE_RUN prefix> <remote command>: bounded, INT-shielded like cfx
# the two shapes safe prints for a missing name (safe vault/errors.go; the first seen live in SBX 2026-10-22):
#   root present, key missing -> "!! no key `instance_name` exists in secret `secret/<g>`"   (seedable)
#   no root at all            -> "!! no secret exists at path `secret/<g>`"                   (wrong Vault / not this broker: never written -- safe set would CREATE it)
safe_out_nokey(){ tr -d '\r' | sed 's/^[^|]*| //' | grep -qF 'no key `instance_name` exists in secret'; }
# safe_keyed <tag> <guid>: the text of the line the tool keyed "<tag> <guid> <text>" (its "2>&1 | sed" suffix puts every
#   answer, whatever stream safe wrote to, on one stdout line); prints "1<TAB><text>" (text may be empty), nothing when no such line
safe_keyed(){ tr -d '\r' | sed 's/^[^|]*| //' | awk -v t="$1" -v g="$2" '$1==t && $2==g {print "1\t" substr($0, length($1)+length($2)+3); exit}'; }
# name_sync <svc_guid> <instance_guid> <new name> <old name>: R_SYNC = insync | set | fail | skipped; 0 unless fail.
#   Known-object check first (checklist row 20): the broker's copy must currently read <old name> (or already
#   <new name>) -- otherwise SAFE_RUN reaches the wrong Vault, or the guid is not this broker's; nothing is written.
name_sync(){
  local sg="$1" g="$2" n="$3" old="$4" t0 out got cmd sr ms; t0=$(date +%s)
  cmd="safe set secret/$g \"instance_name=$(safe_esc "$n")\" && safe get secret/$g:instance_name"
  printf '%s\n' "$cmd" >> "$RUN/name-sync-wave-$WAVE.sh"
  if ! sr=$(safe_run_cmd); then R_SYNC=skipped; ledger_add "$WAVE" "$sg" "" name-sync skipped 0 "$g instance_name=$n -- no SAFE_RUN in $RUN/vault.conf; run name-sync-wave-$WAVE.sh on the broker VM"; say "   name-sync skipped (${g:0:8}): no vault.conf -- queued in name-sync-wave-$WAVE.sh"; return 0; fi
  out=$(safe_x "$sr" "safe get secret/$g:instance_name"); cmdlog SAFE "get secret/$g instance_name" "$?"
  if [ -n "$(printf '%s\n' "$out" | safe_out_value "$n")" ]; then R_SYNC=insync; ledger_add "$WAVE" "$sg" "" name-sync ok $(( ($(date +%s)-t0)*1000 )) "$g instance_name=$n (already set)"; say "   name-sync: ${g:0:8} already '$n'"; return 0; fi
  if printf '%s\n' "$out" | safe_out_nokey; then old="(unset)"   # root present, no instance_name (imported from the old broker; client lab 2026-10-22): seed it -- the UI shows no name until then
  elif [ -z "$(printf '%s\n' "$out" | safe_out_value "$old")" ]; then R_SYNC=fail; ledger_add "$WAVE" "$sg" "" name-sync fail $(( ($(date +%s)-t0)*1000 )) "$g instance_name=$n -- pre-check: the broker's copy is not '$old' (wrong Vault behind SAFE_RUN? not this broker's instance?) -- nothing written: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-160)"; say "   !! name-sync (${g:0:8}): Blacksmith's copy is not '$old' -- nothing written; check SAFE_RUN"; return 1; fi
  out=$(safe_x "$sr" "$cmd"); cmdlog SAFE "set secret/$g instance_name=$n" "$?"
  got=$(printf '%s\n' "$out" | safe_out_value "$n"); ms=$(( ($(date +%s)-t0)*1000 ))
  if [ -n "$got" ]; then R_SYNC=set; ledger_add "$WAVE" "$sg" "" name-sync ok "$ms" "$g instance_name=$n (was '$old'; read back)"; say "   name-sync ok (${g:0:8}: '$old' -> '$n')"; return 0
  else R_SYNC=fail; ledger_add "$WAVE" "$sg" "" name-sync fail "$ms" "$g instance_name=$n -- read-back did not return it: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-160)"; say "   !! name-sync FAILED (${g:0:8}) -- not fatal; later: name-sync --wave $WAVE"; return 1; fi
}

# restart_app <app> <name> <instances> -> 0 when back to all RUNNING (+soak). R_NOTE = how.
restart_app(){
  local ag="$1" app="$2" inst="$3" t0; t0=$(date +%s)
  if [ "$inst" -ge 2 ] && [ -z "${NO_ROLLING:-}" ]; then
    R_NOTE="rolling ($inst instances)"
    cfreq POST "/v3/deployments" "{\"relationships\":{\"app\":{\"data\":{\"guid\":\"$ag\"}}}}" || return 1
    local dg; dg=$(printf '%s' "$R_BODY" | jq -r '.guid // empty'); [ -n "$dg" ] || { R_ERR="deployment created but no guid in response"; return 1; }
    local start st; start=$(date +%s)
    while :; do st=$(cfx "/v3/deployments/$dg" 2>/dev/null | jq -r '"\(.status.value)/\(.status.reason)"' 2>/dev/null)
      case "$st" in FINALIZED/DEPLOYED) break;; FINALIZED/*) R_ERR="deployment $st"; return 1;; esac
      [ $(( $(date +%s) - start )) -ge "$RESTART_TIMEOUT" ] && { R_ERR="deployment still $st after ${RESTART_TIMEOUT}s"; return 1; }; sleep "$JOB_POLL"; done
  else
    R_NOTE="restart ($inst instance)"
    cfreq POST "/v3/apps/$ag/actions/restart" || return 1
  fi
  wait_running "$ag" "$RESTART_TIMEOUT" || return 1
  say "   $app up ($(app_stats "$ag")) -- soak ${SOAK}s"; sleep "$SOAK"
  R_MS=$(( ($(date +%s) - t0) * 1000 )); return 0
}

# rollback_names <svc_guid> <name> <valkey_guid>: the service's names back to where apply found them -- Valkey
#   <name> -> <name>-valkey-staged FIRST (frees the name; a CF rename never reaches the broker, so it works for a
#   Valkey the broker has lost too), then Redis <name>-redis-standby -> <name>, then Blacksmith's copies. Gated on the
#   LIVE CF names, not on the ledger. Each undo is a ledger line 'rename-valkey|rename-standby undone' (not ok =>
#   ledger_done reads the rename as not done and the next apply renames again; svc_staged reads the Valkey as staged
#   again). A failure is recorded as 'rollback-names fail' -- its own step, so the rename lines keep saying what CF
#   has (review 2026-10-20 finding 1: a 'rename-standby fail' here would have left the tool unable to ever undo it).
#   Needed because apps resolve their service BY NAME in VCAP_SERVICES: a rolled-back service that kept the swapped
#   names crashes every app that restarts later -- and a multi-bound app is restarted by its OTHER service's step
#   (SBX wave 6, 2026-10-20). Returns 1 when something could not be undone (R_NAMES tells what).
rollback_names(){
  local sg="$1" name="$2" vk="$3" std="${name}-redis-standby" stn t0 j cur; stn=$(staged_name "$name"); R_NAMES=""
  [ -n "$vk" ] || { [ -z "$(ledger_done "$sg" "" create-valkey)" ] || vk=$(svc_note_guid "$sg"); }   # a voided create (fail after ok) has no valkey to rename: redis only
  if [ -n "$vk" ]; then
    j=$(cfx "/v3/service_instances/$vk" 2>/dev/null)
    if ! cf_json_ok "$j"; then
      if printf '%s' "$j" | jq -e '.errors[0].title=="CF-ResourceNotFound"' >/dev/null 2>&1; then cur=GONE   # purged before the rollback (the hollow advice says after): the name is free, the redis still goes back
      else R_NAMES="cannot read valkey $vk: $(printf '%s' "$j" | jq -r '.errors[0].detail // "no JSON"' 2>/dev/null)"
        ledger_add "$WAVE" "$sg" "" rollback-names fail 0 "$R_NAMES -- names left as they are"; say "   !! rollback: $R_NAMES -- names left as they are"; return 1; fi   # unknown whether <name> is free: stop
    else cur=$(printf '%s' "$j" | jq -r .name); fi; t0=$(date +%s)
    if [ "$cur" = GONE ]; then   # the rename is undone by the purge; the create is VOIDED (as provision records a lost Valkey) so inventory/status say create-failed, not "staged" with a dead guid
      [ -z "$(ledger_done "$sg" "" rename-valkey)" ] || ledger_add "$WAVE" "$sg" "" rename-valkey undone 0 "$name -> (none: valkey $vk not found in CF, purged?) -- name free"
      [ -z "$(ledger_done "$sg" "" create-valkey)" ] || ledger_add "$WAVE" "$sg" "" create-valkey fail 0 "valkey $vk not found in CF (purged before the rollback) -- provision --wave $WAVE creates it again"
      say "   valkey ${vk:0:8} not found in CF (purged?) -- name free; provision --wave $WAVE creates it again"
    elif [ "$cur" = "$stn" ]; then [ -z "$(ledger_done "$sg" "" rename-valkey)" ] || ledger_add "$WAVE" "$sg" "" rename-valkey undone 0 "$name -> $stn (found already renamed back)"; say "   valkey already named $stn"
    elif [ "$cur" = "$name" ]; then
      if cfreq PATCH "/v3/service_instances/$vk" "{\"name\":\"$stn\"}" && { [ -z "$R_JOB" ] || job_wait "$R_JOB" "$BIND_TIMEOUT"; }; then
        ledger_add "$WAVE" "$sg" "" rename-valkey undone $(( ($(date +%s)-t0)*1000 )) "$name -> $stn (rollback)"; say "   valkey renamed back -> $stn (${vk:0:8})"; name_sync "$sg" "$vk" "$stn" "$name"
      else R_NAMES="valkey $vk rename back to $stn failed: $R_ERR"; ledger_add "$WAVE" "$sg" "" rollback-names fail $(( ($(date +%s)-t0)*1000 )) "$R_NAMES -- redis left as $std"; say "   !! rollback: $R_NAMES -- redis left as $std"; return 1; fi   # <name> may still be taken
    else R_NAMES="valkey $vk is named '$cur' (expected '$name' or '$stn') -- not renamed"; ledger_add "$WAVE" "$sg" "" rollback-names fail 0 "$R_NAMES"; say "   !! rollback: $R_NAMES"; fi   # <name> is free: the redis can still go back
  fi
  j=$(cfx "/v3/service_instances/$sg" 2>/dev/null)
  if ! cf_json_ok "$j"; then R_NAMES="${R_NAMES:+$R_NAMES; }cannot read redis $sg: $(printf '%s' "$j" | jq -r '.errors[0].detail // "no JSON"' 2>/dev/null)"; ledger_add "$WAVE" "$sg" "" rollback-names fail 0 "$R_NAMES"; say "   !! rollback: cannot read redis ${sg:0:8} -- left as it is"; return 1; fi
  cur=$(printf '%s' "$j" | jq -r .name); t0=$(date +%s)
  if [ "$cur" = "$name" ]; then [ -z "$(ledger_done "$sg" "" rename-standby)" ] || ledger_add "$WAVE" "$sg" "" rename-standby undone 0 "$std -> $name (found already renamed back)"; say "   redis already named $name"
  elif [ "$cur" = "$std" ]; then
    if cfreq PATCH "/v3/service_instances/$sg" "{\"name\":\"$name\"}" && { [ -z "$R_JOB" ] || job_wait "$R_JOB" "$BIND_TIMEOUT"; }; then
      ledger_add "$WAVE" "$sg" "" rename-standby undone $(( ($(date +%s)-t0)*1000 )) "$std -> $name (rollback)"; say "   redis renamed back -> $name (${sg:0:8})"; name_sync "$sg" "$sg" "$name" "$std"
    else R_NAMES="${R_NAMES:+$R_NAMES; }redis $sg rename back to $name failed: $R_ERR"; ledger_add "$WAVE" "$sg" "" rollback-names fail $(( ($(date +%s)-t0)*1000 )) "$R_NAMES"; say "   !! rollback: redis rename back failed: $R_ERR -- apps that look their service up by name will not find it; rollback --service again"; return 1; fi
  else R_NAMES="${R_NAMES:+$R_NAMES; }redis $sg is named '$cur' (expected '$name' or '$std') -- not renamed"; ledger_add "$WAVE" "$sg" "" rollback-names fail 0 "$R_NAMES"; say "   !! rollback: redis ${sg:0:8} is named '$cur' -- left as it is"; return 1; fi
  [ -z "$R_NAMES" ]
}

# rollback_service <svc_guid> <name> <valkey_guid> <reason>: names back first (rollback_names), then every app of
#   the service back on Redis. An app whose last event is rollback:fail is retried, and one at rollback(ok) that
#   is not fully up gets another restart: its last start saw the swapped names (SBX 2026-10-20, app-028), or
#   the earlier rollback never restarted it (restart:fail was not retried then). A failed restart onto the
#   Valkey (restart:fail) is restarted here like a successful one: the rebind only helps after a new start.
rollback_service(){
  local sg="$1" name="$2" vk="$3" why="$4" ag app aflags last t0 ok bg inst st s
  say "!! ROLLBACK service $name ($(printf '%s' "$sg" | cut -c1-8)): $why"
  if [ -n "${APPF:-}" ]; then say "   (--app override: other apps stay on the valkey, names stay as they are)"
  else rollback_names "$sg" "$name" "$vk" || NAMES_FAILED="${NAMES_FAILED:+$NAMES_FAILED }$sg"; fi
  while IFS=$'\t' read -r ag app aflags; do
    case ",$aflags," in *,no-binding:*) continue;; esac
    last=$(app_last "$sg" "$ag"); case "$last" in ""|team-action) continue;; esac
    local relook=""
    if [ "$last" = rollback ]; then   # rolled back before: looked at again only if its process may still be on the Valkey
      s=$(app_stats "$ag"); case "$s" in */*) ;; *) s=ERR;; esac
      if [ "$s" = ERR ]; then ledger_add "$WAVE" "$sg" "$ag" rollback fail 0 "cause: $why; FAILED: rolled back before, cannot read its instances"; say "   !! $app: rolled back before, cannot read its instances -- check by hand, then 'status --wave $WAVE'"; continue; fi
      if [ "${s%/*}" != "${s#*/}" ] && [ "$(rollback_note_broken "$sg" "$ag")" = true ]; then continue; fi   # broken before the wave and still not up: never on the valkey, nothing to redo
      if [ "$(rollback_skipped_restart "$sg" "$ag")" = true ]; then relook="its last start was for the valkey and the earlier rollback did not restart it"   # RUNNING proves nothing here
      elif [ "${s%/*}" != "${s#*/}" ]; then relook="only $s instance(s) running"
      else continue; fi
    fi
    t0=$(date +%s); ok=1; local did="" br corpse=""
    # 1) Redis binding back (if it was removed). A binding in progress is waited for (binding_ready); the record of a
    #    rebind that FAILED earlier is deleted first -- CF refuses a new binding for the pair while it exists (every
    #    re-run was refused "already bound" until a hand delete; review 2026-10-21).
    br=$(binding_ready "$ag" "$sg")
    case "$br" in ERR*) ok=""; R_ERR="${br#ERR }";; WAIT*) ok=""; R_ERR="${br#WAIT }";; "corpse "*) corpse="${br#corpse }";; esac
    if [ -n "$ok" ] && [ -n "$corpse" ]; then
      if cfreq DELETE "/v3/service_credential_bindings/$corpse" && { [ -z "$R_JOB" ] || job_wait "$R_JOB" "$BIND_TIMEOUT"; }; then did="failed redis binding ${corpse:0:8} deleted"
      else ok=""; R_ERR="failed redis binding $corpse (an earlier rebind) could not be deleted: $R_ERR"; fi
    fi
    if [ -n "$ok" ] && [ "${br%% *}" != ok ]; then
      if cfreq POST "/v3/service_credential_bindings" "{\"type\":\"app\",\"relationships\":{\"app\":{\"data\":{\"guid\":\"$ag\"}},\"service_instance\":{\"data\":{\"guid\":\"$sg\"}}}}" \
         && { [ -z "$R_JOB" ] || job_wait "$R_JOB" "$BIND_TIMEOUT"; }; then did="${did:+$did + }rebind redis"; else ok=""; fi
    fi
    # 2) Valkey binding away
    if [ -n "$ok" ] && [ -n "$vk" ]; then bg=$(binding_guid "$ag" "$vk" any)
      if [ "$bg" = ERR ]; then ok=""; R_ERR="cannot list bindings"
      elif [ -n "$bg" ]; then
        if cfreq DELETE "/v3/service_credential_bindings/$bg" && { [ -z "$R_JOB" ] || job_wait "$R_JOB" "$BIND_TIMEOUT"; }; then did="${did:+$did + }unbind valkey"
        else ok=""
          case "$R_ERR" in *"deployment not found"*)   # the broker has lost this Valkey: CF cannot unbind through it
            R_ERR="$R_ERR -- the broker no longer knows valkey $vk (hollow); purge it from CF (binding included) without the broker: cf curl -X DELETE '/v3/service_instances/$vk?purge=true', then provision --wave $WAVE creates it again";; esac
        fi
      fi
    fi
    # 3) restart if the app was (or failed to be) restarted onto the Valkey, or is not fully up after an earlier
    #    rollback (names were still swapped then, or that rollback skipped the restart) -- never a STOPPED app.
    #    After a rollback FAIL the ledger decides first (restarted onto the Valkey since the last rollback OK -> its
    #    process still holds the Valkey env, RUNNING proves nothing), then the stats (review 2026-10-21, defect 1).
    if [ -n "$ok" ]; then local again=""
      case "$last" in restart|restart:fail|verify|verify:fail|rollback) again=1;;
        rollback:fail) if [ "$(restarted_since_rollback_ok "$sg" "$ag")" = true ]; then again=1
          else s=$(app_stats "$ag"); [ "$s" != ERR ] && [ "${s%/*}" != "${s#*/}" ] && again=1; fi;;   # some instance not RUNNING
        *) [ "$(restarted_since_rollback_ok "$sg" "$ag")" = true ] && again=1;; esac   # any other last line (bind-valkey:blocked, drift:fail, ...): the ledger decides (review 2026-10-21 round 3)
      if [ -n "$again" ]; then st=$(cfx "/v3/apps/$ag" 2>/dev/null | jq -r '.state // empty' 2>/dev/null)
        case "$st" in STARTED|STOPPED) ;; *) ok=""; R_ERR="cannot read app state (${st:-no answer})";; esac   # an API error is not "not started"
        if [ "$st" = STARTED ]; then inst=$(cfx "/v3/apps/$ag/processes/web" 2>/dev/null | jq -r '.instances // empty' 2>/dev/null)
          case "$inst" in ''|*[!0-9]*) ok=""; R_ERR="cannot read instance count (${inst:-no answer})";; esac   # never guess 1: a multi-instance app would lose its rolling restart
          # broken before the wave (restart skipped then): still not fully up -> its process never saw the valkey, no restart
          # (a restart would only fail on it); all RUNNING now -> someone started it since, it may hold the valkey env: restart
          local bb=""; [ -n "$ok" ] && bb=$(app_broken_before "$sg" "$ag")
          if [ -n "$ok" ] && [ -n "$bb" ]; then s=$(app_stats "$ag")
            if [ "$s" = ERR ]; then ok=""; R_ERR="broken before the wave ($bb), cannot read its instances now"
            elif [ "${s%/*}" != "${s#*/}" ]; then did="${did:+$did + }no restart [broken-before: was $bb, now $s -- never on the valkey, restart it by hand if the team restarted it since]"; again=""; say "   $app: broken before the wave ($bb), still $s -- not restarted"
            else say "   $app: broken before the wave ($bb) but all $s RUNNING now -- started since, may hold the valkey env: restarting it"; fi; fi
          if [ -n "$ok" ] && [ -n "$again" ]; then [ -z "$relook" ] || say "   $app: rolled back before, $relook -- restarting it$( [ -n "${APPF:-}" ] && printf ' (names stay as they are)' || printf ' now that the names are back')"
            if restart_app "$ag" "$app" "$inst"; then did="${did:+$did + }restart"; else ok=""; fi; fi; fi; fi; fi
    if [ -n "$ok" ]; then
      if [ "$last" = rollback ] && [ -z "$did" ]; then continue; fi   # looked at again, nothing to do (e.g. STOPPED): no new line
      ledger_add "$WAVE" "$sg" "$ag" rollback ok $(( ($(date +%s)-t0)*1000 )) "cause: $why; $did"; say "   rolled back $app: ${did:-nothing to undo}"
    else ledger_add "$WAVE" "$sg" "$ag" rollback fail $(( ($(date +%s)-t0)*1000 )) "cause: $why; FAILED: $R_ERR"; say "   !! rollback of $app FAILED: $R_ERR -- fix by hand, then 'status --wave $WAVE'"; fi
  done < <(printf '%s\n' "$ROWS" | awk -F'\t' -v s="$sg" '$4==s && !seen[$9]++ {print $9"\t"$8"\t"$12}')
}

# svc_filter: ROWS := the wave's rows for --service (name, or guid prefix). A NAME is unique per space, not per wave: the
#   same name in two spaces (a shared instance's consumers, or just a popular name) matches both, and apply would migrate
#   both (ext 2026-10-25: --service <name> took two services in one go). Several services matched = refused with the
#   guid prefixes to use; no match = refused. svc_select (rollback/confirm/retire) has had this guard since the start.
svc_filter(){ [ -n "${SVCF:-}" ] || return 0
  ROWS=$(printf '%s\n' "$ROWS" | awk -F'\t' -v f="$SVCF" '$3==f || index($4,f)==1'); [ -n "$ROWS" ] || { echo "wave $WAVE: no service matches --service $SVCF"; return 1; }
  local n; n=$(printf '%s\n' "$ROWS" | cut -f4 | sort -u | wc -l | tr -d ' '); [ "$n" = 1 ] && return 0
  echo "!! --service $SVCF matches $n services in wave $WAVE (same name, different spaces) -- nothing done; pick one by its guid prefix:"
  printf '%s\n' "$ROWS" | awk -F'\t' '!s[$4]++ {printf "   --service %s   %s  (%s/%s)\n", substr($4,1,8), $3, $5, $6}'; return 1; }
apply_wave(){
  ROWS=$(wave_rows "$WAVE"); [ -n "$ROWS" ] || { echo "wave $WAVE: no rows in $PLAN"; return 1; }
  svc_filter || return 1
  local nsvc napp; nsvc=$(printf '%s\n' "$ROWS" | cut -f4 | sort -u | wc -l | tr -d ' '); napp=$(printf '%s\n' "$ROWS" | cut -f9 | sort -u | wc -l | tr -d ' ')
  echo "APPLY wave $WAVE: $nsvc service(s), $napp app(s)  run=$RUN  operator=$OP${SURVEY:+  survey=on (a failed app is left as it is, its service's other apps are still tried; rollback after the service's last app or after ${SURVEY_MAX:-3} failed apps; logs in $RUN/survey/)}"
  # gate: preflight (unless --force), then the lock
  if [ -z "${FORCE:-}" ]; then
    local pf; pf=$(cmd_preflight 2>&1); printf '%s\n' "$pf" > "$RUN/preflight-wave-$WAVE.log"
    if printf '%s\n' "$pf" | grep -q '^FAIL'; then printf '%s\n' "$pf" | grep '^FAIL'; echo "!! preflight FAILED -- fix, or --force to override (recorded)"; return 1; fi
    # a preflight that died before its verdict (crash, bash abort) is NOT a pass
    printf '%s\n' "$pf" | grep -q '^PREFLIGHT: OK' || { printf '%s\n' "$pf" | tail -3; echo "!! preflight ended without a verdict -- refusing (see $RUN/preflight-wave-$WAVE.log)"; return 1; }
    echo "preflight: PASS ($(printf '%s\n' "$pf" | grep -c '^WARN') warning(s), $RUN/preflight-wave-$WAVE.log)"
  else ledger_add "$WAVE" "" "" preflight-override ok 0 "--force by $OP"; fi
  if [ -z "${YES:-}" ]; then
    if have_tty; then printf 'Execute wave %s now? type yes: ' "$WAVE"; a=$(ask); [ "$a" = yes ] || { echo "not confirmed"; return 1; }
    else echo "!! not a terminal and no --yes: refusing"; return 1; fi
  fi
  wave_lock "$WAVE" || return 1
  ledger_add "$WAVE" "" "" wave-start ok 0 "$nsvc services, $napp apps${SURVEY:+, survey max ${SURVEY_MAX:-3}}"
  local rc=0; apply_services && apply_apps || rc=1
  write_inventory; wave_unlock; return $rc
}

# ============================================================================ provision (days ahead)
# provision --wave N | --waves A-B [--service X] [--yes]: create the wave's Valkeys NOW, under the staged
#   name <name>-valkey-staged (same plan lookup, leftover rules and assert as a day-of create), so that
#   the client can review runs/<env>/inventory.tsv 2-3 days before the cutover. Redis and apps are not
#   touched; copy-data stays in apply (a copy made days ahead would be stale). apply then renames the
#   staged Valkey to <name> right after the Redis took the standby name. Re-runnable: done services are
#   skipped; a staged Valkey that vanished from CF is recorded (create-valkey fail = void) and created again.
provision_wave(){
  ROWS=$(wave_rows "$WAVE"); [ -n "$ROWS" ] || { echo "wave $WAVE: no rows in $PLAN"; return 1; }
  svc_filter || return 1
  local nsvc; nsvc=$(printf '%s\n' "$ROWS" | cut -f4 | sort -u | wc -l | tr -d ' ')
  echo "PROVISION wave $WAVE: $nsvc service(s) -> Valkeys created now as <name>-valkey-staged; Redis and apps untouched  run=$RUN  operator=$OP"
  local info; info=$(cfcurl "/v3/info"); cf_json_ok "$info" || { echo "!! cf curl /v3/info failed -- not logged in?"; return 1; }
  if [ -z "${YES:-}" ]; then
    if have_tty; then printf 'Provision wave %s now? type yes: ' "$WAVE"; a=$(ask); [ "$a" = yes ] || { echo "not confirmed"; return 1; }
    else echo "!! not a terminal and no --yes: refusing"; return 1; fi
  fi
  wave_lock "$WAVE" || return 1
  svc_arrays
  local sg name sorg ssp plan flags j cur vk rc=0 nseen=0
  while IFS=$'\t' read -r sg name sorg ssp plan flags; do
    halt_check || { rc=1; break; }
    nseen=$((nseen+1))
    j=$(cfx "/v3/service_instances/$sg" 2>/dev/null); cf_json_ok "$j" || { ledger_add "$WAVE" "$sg" "" drift fail 0 "GET service: $(printf '%s' "$j" | jq -r '.errors[0].detail // "no JSON"' 2>/dev/null)"; SKIP[$sg]=1; say "!! $name: cannot read instance $sg -- skipped"; continue; }
    cur=$(printf '%s' "$j" | jq -r .name); local sp; sp=$(printf '%s' "$j" | jq -r '.relationships.space.data.guid')
    local exp="$name"; [ -z "$(ledger_done "$sg" "" rename-standby)" ] || exp="${name}-redis-standby"
    [ "$cur" = "$exp" ] || { ledger_add "$WAVE" "$sg" "" drift fail 0 "expected name '$exp', CF has '$cur'"; SKIP[$sg]=1; say "!! $name: guid $sg is named '$cur' -- skipped"; continue; }
    if [ -n "$(ledger_done "$sg" "" create-valkey)" ]; then
      vk=$(svc_note_guid "$sg"); [ -n "$vk" ] || { ledger_add "$WAVE" "$sg" "" drift fail 0 "create-valkey recorded but no guid in its note"; SKIP[$sg]=1; say "!! $name: create-valkey recorded without a guid -- skipped"; continue; }
      if [ -z "$(svc_staged "$sg")" ]; then say "$name: valkey already created (${vk:0:8}), not staged -- nothing to do"; continue; fi
      j=$(cfx "/v3/service_instances/$vk" 2>/dev/null)
      if cf_json_ok "$j"; then
        local vst; vst=$(printf '%s' "$j" | jq -r '"\(.last_operation.type) \(.last_operation.state)"')
        case "$vst" in *" succeeded") say "$name: staged valkey already there (${vk:0:8}, '$(printf '%s' "$j" | jq -r .name)')";;
          *) ledger_add "$WAVE" "$sg" "" drift fail 0 "staged valkey $vk last_operation=$vst -- not touched"; SKIP[$sg]=1; say "!! $name: staged valkey ${vk:0:8} last operation is '$vst' -- not touched; fix by hand (delete it, provision again)";; esac
        continue
      fi
      ledger_add "$WAVE" "$sg" "" create-valkey fail 0 "staged valkey $vk gone from CF ($(printf '%s' "$j" | jq -r '.errors[0].detail // "no JSON"' 2>/dev/null)) -- creating again"; say "!! $name: staged valkey ${vk:0:8} gone from CF -- creating again"
    fi
    svc_create_issue "$sg" "$name" "$sp" "$plan" "$(staged_name "$name")"
    [ -z "$GATE_HALT" ] || { rc=1; break; }   # a halt inside the --max-inflight gate (nothing issued for this service): the wave halts here, not "provisioned"
  done < <(printf '%s\n' "$ROWS" | awk -F'\t' '!seen[$4]++ {print $4"\t"$3"\t"$5"\t"$6"\t"$7"\t"$12}')
  svc_create_wait
  [ -z "${MAXINFLIGHT:-}" ] || { inflight_count || true; say "--max-inflight $MAXINFLIGHT: this wave the gate held the next create back $GATE_WAITS time(s), ${GATE_SECS}s in all; ${GATE_N:-?} create(s) in progress on the Valkey plans now"; }
  local nskip=0; for sg in "${!SKIP[@]}"; do nskip=$((nskip+1)); done
  if [ "$rc" = 0 ]; then ledger_add "$WAVE" "" "" provision ok 0 "$nsvc services, $nskip failed/skipped"
    say "wave $WAVE provisioned ($nskip service(s) failed/skipped) -- review $RUN/inventory.tsv; status --wave $WAVE"
  else ledger_add "$WAVE" "" "" provision ok 0 "halted after $nseen of $nsvc services ($nskip failed/skipped); the issued creates were waited for"
    say "wave $WAVE HALTED after $nseen of $nsvc service(s) -- the rest is untouched; provision --wave $WAVE again to continue"; fi
  write_inventory; wave_unlock
  [ -z "${ISSUE_STOP:-}" ] || { say "!! not every create of wave $WAVE was issued ($ISSUE_STOP) -- no later wave is started by this run"; rc=1; }
  return $rc
}
cmd_provision(){
  local list; list=$(wave_list); [ -n "$list" ] || { echo "usage: migrate.sh provision --wave N | --waves A-B [--service X] [--max-inflight N] [--yes] [--run dir]"; exit 1; }
  wave0_guard "$list"
  [ -s "$PLAN" ] || { echo "no $PLAN"; exit 1; }
  [ -z "${MAXINFLIGHT:-}" ] || [[ "$MAXINFLIGHT" =~ ^[1-9][0-9]*$ ]] || { echo "!! --max-inflight: a whole number above 0 (the director's free workers), got '$MAXINFLIGHT' -- nothing done"; exit 1; }
  STOP_REQ=0; trap 'STOP_REQ=1; echo; echo "!! Ctrl-C: the running step completes and is recorded, then provision stops"' INT
  trap 'write_inventory; inventory_counts; wave_unlock' EXIT     # the inventory is current however provision ends
  ISSUE_STOP=""; local w; for w in $list; do WAVE="$w"; provision_wave || { echo "!! stopped at wave $w"; return 1; }; done
  echo "next: migrate.sh provision-status --run $RUN (ledger view) ; provision-check --run $RUN (reads every Redis and Valkey back from CF: same space/org, same plan, last operation)"
}

# ============================================================================ inventory + name-sync
# inventory.tsv: one line per (app, Redis, Valkey) with the names both carry NOW and the service's state
#   (not-provisioned | staged | cut-over | create-failed) -- the file the client reviews after provision.
#   Regenerated from plan + ledger by provision, apply and status. Names inside: it stays in the env.
write_inventory(){
  [ -s "$PLAN" ] || return 0
  { [ -s "$LEDGER" ] && ledger_lines; true; } | jq -rs '
    [.[] | select(.app=="" and .service!="")] | group_by(.service) | .[]
    | { s: .[0].service,
        ren: ((map(select(.step=="rename-standby" and (.outcome=="ok" or .outcome=="undone"))) | last) as $x | $x != null and $x.outcome=="ok"),   # undone by a rollback = not renamed
        rv:  ((map(select(.step=="rename-valkey"  and (.outcome=="ok" or .outcome=="undone"))) | last) as $x | $x != null and $x.outcome=="ok"),
        rvu: ((map(select(.step=="rename-valkey"  and (.outcome=="ok" or .outcome=="undone"))) | last) as $x | $x != null and $x.outcome=="undone"),
        cv:  (map(select(.step=="create-valkey")) | last),
        lastev: (map(select(.step!="name-sync" and .step!="name-check")) | last) }
    | [ .s, (.ren|tostring), (.rv|tostring), (.rvu|tostring),
        (if .cv.outcome=="ok" then (.cv.note | [scan("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")][0] // "") else "" end),
        (if .cv.outcome=="ok" then (.cv.note | test("\\(staged") | tostring) else "false" end),
        (if .cv.outcome=="fail" then "create-failed" elif .lastev.step=="drift" then "drift" else "" end),
        (if .cv.outcome=="fail" then .cv.note elif .lastev.step=="drift" then .lastev.note else "" end) ] | @tsv' > "$RUN/.svc.tsv"
  awk -F'\t' -v OFS='\t' '
    FILENAME==ARGV[1] { ren[$1]=$2; rv[$1]=$3; vk[$1]=$5; stg[$1]=($6=="true" || $4=="true") ? "true" : "false"; cf[$1]=$7; nt[$1]=$8; next }   # $4: renamed back by a rollback = staged again
    FNR==1 { print "wave","app","app_guid","org","space","redis_name","redis_guid","valkey_name","valkey_guid","plan","state","note"; next }
    { s=$4; n=$3; rn=(ren[s]=="true") ? n "-redis-standby" : n
      if (vk[s]=="")                          { vn="-"; st=(cf[s]!="" ? cf[s] : "not-provisioned") }
      else if (stg[s]=="true" && rv[s]!="true") { vn=n "-valkey-staged"; st=(cf[s]=="drift" ? "drift" : "staged") }
      else                                    { vn=n; st="cut-over" }
      print $1, $8, $9, $5, $6, rn, s, vn, (vk[s]=="" ? "-" : vk[s]), $7, st, nt[s] }' "$RUN/.svc.tsv" "$PLAN" > "$RUN/inventory.tsv"
  rm -f "$RUN/.svc.tsv"
}
# inventory_counts: one line of counts over inventory.tsv (services, not app lines; no names) -- printed when
#   provision ends, however it ends (EXIT trap), so a killed run still leaves the file and its summary.
inventory_counts(){ [ -s "$RUN/inventory.tsv" ] || return 0
  awk -F'\t' 'NR>1 && !seen[$7]++ { n++; c[$11]++ } END { printf "inventory: %d services -- staged %d, cut-over %d, not-provisioned %d, create-failed %d, drift %d  (%s)\n", n, c["staged"], c["cut-over"], c["not-provisioned"], c["create-failed"], c["drift"], FILENAME }' "$RUN/inventory.tsv"; }

# provision-status [--wave N]: where provision stands, from the ledger only (safe while provision runs; no CF
#   calls): per wave services / staged / cut-over / create-failed / not-provisioned / drift, a TOTAL line; with
#   --wave N one line per service (state, staged valkey guid, last note). provision-check is the live CF check.
cmd_provstatus(){
  [ -s "$PLAN" ] || { echo "no $PLAN -- run: migrate.sh plan <merged_report.csv>"; exit 1; }
  write_inventory
  if [ -n "$WAVE" ]; then
    echo "PROVISION STATUS wave $WAVE  (ledger view; live check: provision-check --wave $WAVE)"
    awk -F'\t' -v w="$WAVE" 'NR>1 && $1==w && !seen[$7]++ { printf "  %-10s %-40s %-8s %s\n", $11, $6, substr($9,1,8), $12 }' "$RUN/inventory.tsv"
  fi
  awk -F'\t' 'NR>1 && !seen[$7]++ { w=$1; if (!(w in ww)) { ww[w]=1; order[++n]=w }; c[w,$11]++; t[w]++; T[$11]++; N++ }
    END { printf "%-6s %9s %7s %9s %13s %16s %6s\n", "wave", "services", "staged", "cut-over", "create-failed", "not-provisioned", "drift"
      for (i=1;i<=n;i++) for (j=i+1;j<=n;j++) if (order[j]+0 < order[i]+0) { x=order[i]; order[i]=order[j]; order[j]=x }   # waves in number order, not plan-file order
      for (i=1;i<=n;i++) { w=order[i]; printf "%-6s %9d %7d %9d %13d %16d %6d\n", w, t[w], c[w,"staged"], c[w,"cut-over"], c[w,"create-failed"], c[w,"not-provisioned"], c[w,"drift"] }
      printf "%-6s %9d %7d %9d %13d %16d %6d\n", "TOTAL", N, T["staged"], T["cut-over"], T["create-failed"], T["not-provisioned"], T["drift"]
      if (T["create-failed"]+T["not-provisioned"]+T["drift"] > 0) printf "%d service(s) still without a usable valkey -- provision --waves A-B again (a create-failed leftover is deleted and created again; wait while a create is in progress)\n", T["create-failed"]+T["not-provisioned"]+T["drift"]
      else printf "all %d services provisioned -- next: provision-check (live CF check)\n", N }' "$RUN/inventory.tsv"
}

# ============================================================================ provision-check (read-only)
# provision-check [--wave N | --waves A-B]  (default: every wave in the plan): for every service of the plan,
#   read the Redis AND its Valkey from CF now and compare what the client wants proven after provision:
#     same space (GUID) and so the same org (the space's org, named for the report), same plan NAME under the
#     valkey offering, Valkey's last operation succeeded, Valkey named <name>-valkey-staged (or <name> once
#     renamed by apply). A service with no Valkey in the ledger, or whose Valkey is gone from CF, is MISSING.
#   Writes $RUN/provision-check.tsv (one line per service, names inside -> stays in the env) and ends with the
#   verdict line to paste out: PROVISION-CHECK: OK|FAIL (n of n staged, missing, mismatched, api-errors).
#   Writes nothing to the ledger. The verdict is printed only after every service was walked (gate rule: a
#   crash before it is a refusal, never a pass). Exit 1 on FAIL.
# The BOSH half (added 2026-10-21 after the hollow Valkey): CF's "create succeeded" is the broker's word, and
#   Blacksmith answers "succeeded" for an instance it has lost. So `bosh deployments --json` is read once
#   through BOSH_CMD (env, or a BOSH_CMD=... line in $RUN/bosh.conf, e.g. "genesis @sbx-us b") and every
#   Valkey must have a deployment ending in its guid (<plan id>-<guid>). Succeeded in CF + no deployment =
#   HOLLOW (purge advice in the detail). No BOSH_CMD = refused unless --no-bosh; a failed listing = API-ERROR
#   for every service with a Valkey, never a pass. Output goes to files, never through a pipe (the genesis
#   wrapper hangs on a closed pipe), and the wrapper stays in the terminal's foreground process group (see TMOB:
#   it wraps bosh in script(1)); $RUN/.bosh-deployments (and .bosh-raw* on a failure) stay as evidence.
#   Which director: the listing must hold the plan's REDIS deployments (they are Blacksmith's for sure);
#   a listing without any of them is the wrong director (e.g. the env's own), not "everything hollow".
bosh_cmd(){ local b="${BOSH_CMD:-}"
  [ -n "$b" ] || { [ -s "$RUN/bosh.conf" ] && b=$(sed -n 's/^BOSH_CMD=//p' "$RUN/bosh.conf" | tail -1 | sed 's/[[:space:]]*#.*$//; s/[[:space:]]*$//' | sed "s/^[\"']\(.*\)[\"']\$/\1/"); }
  [ -n "$b" ] || return 1; printf '%s' "$b"; }
bosh_deployments(){ # bosh_deployments <out file>: deployment names one per line; R_ERR + 1 on any failure
  local out="$1" b raw="$RUN/.bosh-raw"; b=$(bosh_cmd) || { R_ERR="no BOSH_CMD in the environment and no BOSH_CMD= line in $RUN/bosh.conf"; return 1; }
  # No INT shield here (unlike cfx): the check is read-only, so Ctrl-C may kill the wrapper; stdin is left alone on
  # purpose (script(1) wants the terminal). The error shown is the TAIL of stderr: genesis prints its banner and
  # deprecation warnings first and the real cause last.
  local rc=0; ( exec $TMOB $b deployments --json ) > "$raw" 2> "$raw.err" || rc=$?
  if [ "$rc" != 0 ]; then
    if [ "$rc" = 124 ]; then
      # --foreground signals only the wrapper (perl), which bails without killing its script(1)+bosh child; those
      # would keep the terminal in raw mode until bosh gives up. They are in our process group with the listing
      # on their command line: end them, then put the terminal back (review, 2026-10-21).
      pkill -TERM -g "$(ps -o pgid= -p $$ | tr -d ' ')" -f 'deployments --json' 2>/dev/null; stty sane < /dev/tty 2>/dev/null
      R_ERR="'$b deployments --json' gave no answer within ${BOSH_TIMEOUT}s (wrapper killed, its bosh ended; BOSH_TIMEOUT=<s> to wait longer; see $raw.err)"
    elif grep -q 'authenticate against .* vault\|vault session at .* has expired\|Genesis can automatically' "$raw.err"; then
      # genesis asks for the vault login only when stdin AND stdout are a terminal (Term.pm in_controlling_terminal); here
      # stdout is this file, so it bails with its list of env-var methods instead (SBX, 2026-10-21)
      R_ERR="'$b deployments --json' failed (rc $rc): no valid vault session, and genesis cannot ask for the login while its output is captured -- run '$b env' once in this shell (it asks for the vault login and stores the session), then provision-check again"
    else   # bosh --json puts director errors in .Lines (stdout), genesis its banner/warnings on stderr: the tail of each
      R_ERR="'$b deployments --json' failed (rc $rc): $( { sed -n '/^{/,$p' "$raw" | jq -r '.Lines[]?' 2>/dev/null | tr '\n' ' ' | tail -c 120; grep -v '^$' "$raw.err" | tr '\n' ' ' | tail -c 120; } )"; fi
    return 1; fi
  sed "s/$(printf '\033')\[[0-9;]*m//g" "$raw" | sed -n '/^{/,$p' | jq -r '.Tables[0].Rows[].name' > "$out" 2>/dev/null \
    || { R_ERR="'$b deployments --json': no JSON Tables in the output: $(head -c 120 "$raw" | tr '\n' ' ')"; return 1; }   # ESC via printf: BSD sed has no \x1b
  [ -s "$out" ] || { R_ERR="'$b deployments --json' listed no deployment at all -- wrong director? (Blacksmith's director always has its own deployments)"; return 1; }
  rm -f "$raw" "$raw.err"; }
cmd_provcheck(){
  [ -s "$PLAN" ] || { echo "no $PLAN -- run: migrate.sh plan <merged_report.csv>"; exit 1; }
  local list; list=$(wave_list); [ -n "$list" ] || list=$(awk -F'\t' 'NR>1 {print $1}' "$PLAN" | sort -un | paste -sd' ' -)
  local info; info=$(cfcurl "/v3/info"); cf_json_ok "$info" || { echo "!! cf curl /v3/info failed -- not logged in?"; exit 1; }
  local deps="$RUN/.bosh-deployments" bosh_mode bosh_err="" bosh_note
  if [ -n "${NO_BOSH:-}" ]; then bosh_mode=skipped; bosh_note="NOT CHECKED (--no-bosh)"; echo "bosh: NOT CHECKED (--no-bosh) -- a Valkey CF calls succeeded may still have no BOSH deployment (hollow)"
  elif ! bosh_cmd >/dev/null; then echo "!! provision-check needs BOSH: put BOSH_CMD=\"genesis @<env> b\" in $RUN/bosh.conf (or export BOSH_CMD), or pass --no-bosh to check CF only"; exit 1
  elif bosh_deployments "$deps"; then bosh_mode=on
    # right director? the plan's Redis deployments must be in the listing (a Valkey-free listing from the wrong director would read as "all hollow")
    local nred=0 nredok=0 rg; for w in $list; do for rg in $(wave_rows "$w" | awk -F'\t' '!seen[$4]++ {print $4}'); do nred=$((nred+1)); grep -q -- "-$rg\$" "$deps" && nredok=$((nredok+1)); done; done
    if [ "$nredok" = 0 ]; then bosh_mode=error; bosh_err="'$(bosh_cmd) deployments' lists $(wc -l < "$deps" | tr -d ' ') deployments but none of the plan's $nred Redis -- wrong director? (BOSH_CMD must reach the director Blacksmith deploys through)"
      echo "!! bosh: $bosh_err -- every service with a valkey is API-ERROR below"
    else echo "bosh: $(wc -l < "$deps" | tr -d ' ') deployments listed by '$(bosh_cmd)' ($nredok of $nred Redis of the plan found)"; fi
  else bosh_mode=error; bosh_err="$R_ERR"; echo "!! bosh: $bosh_err -- every service with a valkey is API-ERROR below; fix BOSH_CMD (or --no-bosh to check CF only)"; fi
  local out="$RUN/provision-check.tsv" checked_at old; checked_at=$(now)
  # the lines of waves NOT checked this run are kept (preflight gates every wave on its line); checked waves are replaced
  old=$(awk -F'\t' -v ws=" $list " 'NR>1 && index(ws, " "$1" ")==0' "$out" 2>/dev/null)
  printf 'wave\tservice\tredis_guid\tvalkey_guid\torg\tspace\tredis_plan\tvalkey_plan\tvalkey_offering\tvalkey_last_op\tresult\tdetail\tbosh\tchecked_at\n' > "$out"
  [ -z "$old" ] || printf '%s\n' "$old" >> "$out"
  declare -A PLN PLO SPN SPO ORN
  # plan_info <guid> -> PLN[g]=name PLO[g]=offering name (GET /v3/service_plans/<g>?include=service_offering); "" on error
  plan_info(){ [ -n "${1:-}" ] || return 1; [ -n "${PLN[$1]:-}" ] && return 0; local j; j=$(cfcurl "/v3/service_plans/$1?include=service_offering")
    cf_json_ok "$j" || return 1
    PLN[$1]=$(printf '%s' "$j" | jq -r '.name // empty'); PLO[$1]=$(printf '%s' "$j" | jq -r '.included.service_offerings[0].name // empty')
    [ -n "${PLN[$1]}" ] && [ -n "${PLO[$1]}" ] || { PLN[$1]=""; return 1; }; }
  # space_info <guid> -> SPN[g]=space name SPO[g]=org guid ORN[org guid]=org name; "" on error
  space_info(){ [ -n "${1:-}" ] || return 1; [ -n "${SPN[$1]:-}" ] && return 0; local j; j=$(cfcurl "/v3/spaces/$1"); cf_json_ok "$j" || return 1
    local sn so; sn=$(printf '%s' "$j" | jq -r '.name // empty'); so=$(printf '%s' "$j" | jq -r '.relationships.organization.data.guid // empty')
    [ -n "$sn" ] && [ -n "$so" ] || return 1
    if [ -z "${ORN[$so]:-}" ]; then j=$(cfcurl "/v3/organizations/$so"); cf_json_ok "$j" || return 1
      local on; on=$(printf '%s' "$j" | jq -r '.name // empty'); [ -n "$on" ] || return 1; ORN[$so]="$on"; fi
    SPN[$1]="$sn"; SPO[$1]="$so"; }   # the cache entry is written only once space AND org are known (a failed org GET must not poison it)
  local w sg name sorg ssp plan flags nsvc=0 nok=0 nmiss=0 nmis=0 nerr=0 nstg=0 ncut=0 nhol=0 nbosh=0 nbchk=0 nret=0
  for w in $list; do
    while IFS=$'\t' read -r sg name sorg ssp plan flags; do [ -n "$sg" ] || continue
      # a retired service (wave 0 of a plan --done) has no standby to read any more: counted apart, never MISSING
      if [ "$(ledger_lines | jq -r --arg s "$sg" 'select(.service==$s and .app=="" and .step=="retire" and .outcome=="ok") | .step' | tail -1)" = retire ]; then
        nret=$((nret+1)); printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$w" "$name" "$sg" "-" "-" "-" "-" "-" "-" "-" RETIRED "standby deleted (retire recorded) -- not checked" "-" "$checked_at" >> "$out"
        printf '%-8s wave %-3s %-40s %s\n' RETIRED "$w" "$name" "standby deleted (retire recorded) -- not checked"; continue; fi
      nsvc=$((nsvc+1)); local res detail="" vk="" vn="-" vpn="-" vpo="-" vlo="-" rpn="-" on="-" spn="-" bdep="-" j vj
      j=$(cfcurl "/v3/service_instances/$sg")
      if ! cf_json_ok "$j"; then res=API-ERROR; detail="GET redis: $(printf '%s' "$j" | jq -r '.errors[0].detail // "no JSON"' 2>/dev/null)"
      else
        local rsp rpl; rsp=$(printf '%s' "$j" | jq -r '.relationships.space.data.guid // empty'); rpl=$(printf '%s' "$j" | jq -r '.relationships.service_plan.data.guid // empty')
        if ! plan_info "$rpl"; then res=API-ERROR; detail="GET redis plan $rpl failed or had no name/offering"
        elif ! space_info "$rsp"; then res=API-ERROR; detail="GET space $rsp / its org failed"
        else
          rpn="${PLN[$rpl]}"; spn="${SPN[$rsp]}"; on="${ORN[${SPO[$rsp]}]}"
          [ -z "$(ledger_done "$sg" "" create-valkey)" ] || vk=$(svc_note_guid "$sg")
          if [ -z "$vk" ]; then res=MISSING; detail="no valkey in the ledger (not provisioned, or its create failed)"
            local lj; if lj=$(cflist "/v3/service_instances?names=$(staged_name "$name")&space_guids=$rsp"); then
              local og ost; og=$(printf '%s' "$lj" | jq -r '.resources[0].guid // empty'); ost=$(printf '%s' "$lj" | jq -r '.resources[0] | "\(.last_operation.type) \(.last_operation.state)"' 2>/dev/null)
              [ -z "$og" ] || detail="an instance the ledger does not know carries '$(staged_name "$name")' ($og, $ost) -- provision adopts it once its create succeeded, deletes it if it failed, refuses while in progress (wait, then provision again)"
            else res=API-ERROR; detail="no valkey in the ledger, and listing the staged name in the space failed (API error)"; fi
          else
            vj=$(cfcurl "/v3/service_instances/$vk")
            if ! cf_json_ok "$vj"; then
              if printf '%s' "$vj" | jq -e '.errors[0].title=="CF-ResourceNotFound"' >/dev/null 2>&1; then res=MISSING; detail="valkey $vk (ledger) gone from CF -- provision again records the loss and creates it"
              else res=API-ERROR; detail="GET valkey $vk: $(printf '%s' "$vj" | jq -r '.errors[0].detail // "no JSON"' 2>/dev/null)"; fi
            else
              local vsp vpl; vn=$(printf '%s' "$vj" | jq -r .name); vsp=$(printf '%s' "$vj" | jq -r '.relationships.space.data.guid // empty'); vpl=$(printf '%s' "$vj" | jq -r '.relationships.service_plan.data.guid // empty')
              vlo=$(printf '%s' "$vj" | jq -r '"\(.last_operation.type) \(.last_operation.state)"')
              if ! plan_info "$vpl"; then res=API-ERROR; detail="GET valkey plan $vpl failed or had no name/offering"
              else
                vpn="${PLN[$vpl]}"; vpo="${PLO[$vpl]}"; local exp; exp=$(staged_name "$name"); [ -n "$(svc_staged "$sg")" ] || exp="$name"
                local mm=0
                [ "$vsp" = "$rsp" ] || { mm=1; detail="$detail; space differs (valkey in $vsp, redis in $rsp)"; }
                [ "$vpo" = valkey ] || { mm=1; detail="$detail; offering is '$vpo', not valkey"; }
                [ "$vpn" = "$rpn" ] || { mm=1; detail="$detail; plan name '$vpn' != redis plan '$rpn'"; }
                [ "$vpn" = "$plan" ] || { mm=1; detail="$detail; plan name '$vpn' != planned '$plan'"; }
                [ "${vlo#* }" = succeeded ] || { mm=1; detail="$detail; last operation '$vlo'"; }
                if [ "$vn" = "$exp" ]; then :; elif [ "$exp" != "$name" ] && [ "$vn" = "$name" ]; then detail="$detail; already carries '$name' (renamed, ledger line missing -- apply records it)"; else mm=1; detail="$detail; named '$vn', expected '$exp'"; fi
                detail="${detail#; }"; if [ "$mm" = 1 ]; then res=MISMATCH; else res=OK; detail="same space/org, plan '$vpn', $vlo${detail:+; $detail}"; fi
                # the BOSH half: the deployment <plan id>-<guid> must exist for a Valkey CF calls succeeded
                case "$bosh_mode" in
                  on) nbchk=$((nbchk+1))
                      if grep -q -- "-$vk\$" "$deps"; then bdep=present; nbosh=$((nbosh+1)); detail="$detail; bosh deployment present"
                      elif [ "${vlo#* }" = succeeded ]; then bdep=none; res=HOLLOW
                        local adv; if [ "$vn" = "$exp" ] && [ "$exp" != "$name" ]; then adv="purge it from CF without the broker: cf curl -X DELETE '/v3/service_instances/$vk?purge=true', then provision --wave $w creates it again"
                        else adv="it is cut over: rollback --wave $w --service $name first (names and apps back; the unbind from it fails, expected), then purge it: cf curl -X DELETE '/v3/service_instances/$vk?purge=true', then provision --wave $w creates it again"; fi
                        detail="CF says '$vlo' but BOSH has no deployment for $vk (the broker lost it) -- $adv${detail:+; $detail}"
                      else bdep=none; detail="$detail; no bosh deployment (yet: $vlo)"; fi;;
                  skipped) bdep=skipped;;
                  *) bdep="?"; res=API-ERROR; detail="bosh listing failed ($bosh_err); CF side: $detail";;
                esac
              fi
            fi
          fi
        fi
      fi
      case "$res" in OK) nok=$((nok+1)); if [ "$vn" = "$name" ]; then ncut=$((ncut+1)); else nstg=$((nstg+1)); fi;; MISSING) nmiss=$((nmiss+1));; MISMATCH) nmis=$((nmis+1));; HOLLOW) nhol=$((nhol+1));; *) nerr=$((nerr+1));; esac
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$w" "$name" "$sg" "${vk:--}" "$on" "$spn" "$rpn" "$vpn" "$vpo" "$vlo" "$res" "$detail" "$bdep" "$checked_at" >> "$out"
      printf '%-8s wave %-3s %-40s %s\n' "$res" "$w" "$name" "$detail"
    done < <(wave_rows "$w" | awk -F'\t' '!seen[$4]++ {print $4"\t"$3"\t"$5"\t"$6"\t"$7"\t"$12}')
  done
  echo "written: $out"
  case "$bosh_mode" in on) bosh_note="$nbosh of $nbchk valkeys have a deployment";; error) bosh_note="listing FAILED";; esac
  local retnote=""; [ "$nret" = 0 ] || retnote="; $nret retired, not checked"
  if [ "$nsvc" -gt 0 ] && [ "$nok" = "$nsvc" ]; then echo "PROVISION-CHECK: OK ($nok of $nsvc ok: $nstg staged, $ncut cut-over; 0 missing, 0 mismatched, 0 hollow, 0 api-errors; bosh: $bosh_note$retnote)"
  else echo "PROVISION-CHECK: FAIL ($nok of $nsvc ok, $nmiss missing, $nmis mismatched, $nhol hollow, $nerr api-errors; bosh: $bosh_note$retnote)"; exit 1; fi
}
# name-sync --wave N | --waves A-B: for every rename the ledger holds (Redis -> standby, staged Valkey -> name)
#   read Blacksmith's copy back through SAFE_RUN and set the ones that differ. The check-after-one-
#   reconciler-cycle step (a set that lands mid-cycle can be overwritten; primer state-loops-vault).
ledger_last_rename(){ [ -s "$LEDGER" ] || return 0   # ledger_last_rename <svc> <rename-standby|rename-valkey> -> ok | undone | ""
  ledger_lines | jq -r --arg s "$1" --arg st "$2" 'select(.service==$s and .app=="" and .step==$st and (.outcome=="ok" or .outcome=="undone")) | .outcome' | tail -1; }
cmd_namesync(){
  local list; list=$(wave_list); [ -n "$list" ] || { echo "usage: migrate.sh name-sync --wave N | --waves A-B [--run dir]   (needs $RUN/vault.conf with SAFE_RUN=...)"; exit 1; }
  [ -s "$PLAN" ] || { echo "no $PLAN"; exit 1; }
  local sr; sr=$(safe_run_cmd) || { echo "!! no SAFE_RUN in $RUN/vault.conf -- run the name-sync-wave-N.sh files on the broker VM instead"; exit 1; }
  local w sg name insync=0 set=0 failed=0
  for w in $list; do WAVE="$w"
    while IFS=$'\t' read -r sg name; do
      # old name = what Blacksmith stored at provision: <name> for the Redis, the staged name for a provisioned Valkey
      local lr lv; lr=$(ledger_last_rename "$sg" rename-standby); lv=$(ledger_last_rename "$sg" rename-valkey)   # ok = renamed, undone = renamed back, "" = never
      case "$lr" in ok) name_sync "$sg" "$sg" "${name}-redis-standby" "$name";; undone) name_sync "$sg" "$sg" "$name" "${name}-redis-standby";; esac
      [ -z "$lr" ] || case "$R_SYNC" in insync) insync=$((insync+1));; set) set=$((set+1));; *) failed=$((failed+1));; esac
      case "$lv" in ok) name_sync "$sg" "$(svc_note_guid "$sg")" "$name" "$(staged_name "$name")";; undone) name_sync "$sg" "$(svc_note_guid "$sg")" "$(staged_name "$name")" "$name";; esac
      [ -z "$lv" ] || case "$R_SYNC" in insync) insync=$((insync+1));; set) set=$((set+1));; *) failed=$((failed+1));; esac
    done < <(wave_rows "$w" | awk -F'\t' '!seen[$4]++ {print $4"\t"$3}')
  done
  echo "name-sync: $insync in sync, $set set now, $failed failed; still pending: $(WAVE="" namesync_pending) -- status shows the footer until it is 0"
  [ "$failed" = 0 ]
}

# name-check [--fix] [--wave N | --waves A-B] (default: every wave in the plan): Blacksmith's copy of each wave
#   service's name BEFORE the migration. Client lab 2026-10-22: instances imported from the old broker carry no
#   instance_name in their Vault root -> no name in the broker UI, and name-sync's known-object pre-check refuses
#   them. ONE SAFE_RUN call per wave (gets), one more for the seeds: every answer comes back on a line keyed by the
#   full guid, whatever stream safe wrote to, so an expired token / dead wrapper can never read as "all unset".
#   Per service: in sync | unset (root present, key missing; --fix seeds the CF name and reads it back) | absent
#   (no root: wrong Vault or not this broker's instance -- never written) | mismatch (another name -- never
#   written, reported) | unanswered. Recorded as name-check ok|fail (service-level, cosmetic like name-sync:
#   never a phase); preflight WARNs on fails and on services never checked. Exit 1 when any service is not ok.
nc_kind(){ # nc_kind <safe output> <guid> <expected name> -> "<kind>\t<text>": insync | unset | absent | mismatch | error | empty | none
  local k t; k=$(printf '%s\n' "$1" | safe_keyed NC "$2"); [ -n "$k" ] || { printf 'none\t'; return; }; t="${k#1	}"
  if [ "$t" = "$3" ]; then printf 'insync\t%s' "$t"
  else case "$t" in
    *'no key `instance_name` exists in secret'*) printf 'unset\t%s' "$t";;
    *'no secret exists at path'*) printf 'absent\t%s' "$t";;
    "") printf 'empty\t';;                         # an empty stored value? never seen live -- reported, not written (review 2026-10-23)
    '!!'*|'bash:'*|'-bash:'*|'sh:'*|'sudo:'*|*': command not found'*|*'Permission denied'*) printf 'error\t%s' "$t";;   # safe's own errors, or the VM shell's (PATH without safe, sudo refused)
    *) printf 'mismatch\t%s' "$t";; esac; fi; }
# nc_expected <svc guid> <plan name> -> the name Blacksmith's copy must hold NOW: the plan name, or <name>-redis-standby once
#   the ledger says the Redis was renamed (review 2026-10-23: a weekly name-check after wave 1 said MISMATCH on every
#   migrated service, and --fix would have seeded the stale pre-rename name on a root left unset by a timed-out name-sync)
nc_expected(){ if [ "$(ledger_last_rename "$1" rename-standby)" = ok ]; then printf '%s-redis-standby' "$2"; else printf '%s' "$2"; fi; }
namecheck_last(){ [ -s "$LEDGER" ] || return 0   # namecheck_last <svc guid> -> "<outcome>\t<note without the leading guid>" of its last name-check line, "" when never checked
  ledger_lines | jq -r --arg s "$1" 'select(.service==$s and .app=="" and .step=="name-check") | .outcome+"\t"+(.note|sub("^[^ ]+ ";""))' | tail -1; }
cmd_namecheck(){
  [ -s "$PLAN" ] || { echo "no $PLAN"; exit 1; }
  local list; list=$(wave_list); [ -n "$list" ] || list=$(awk -F'\t' 'NR>1 {print $1}' "$PLAN" | sort -un | paste -sd' ' -)
  local sr; sr=$(safe_run_cmd) || { echo "!! no SAFE_RUN in $RUN/vault.conf -- name-check needs the broker's Vault (see RUNBOOK §1)"; exit 1; }
  local w sg name cmd out t0 ms kind text tot=0 tins=0 tuns=0 tseed=0 tmis=0 tabs=0 tnone=0 bad=0
  for w in $list; do WAVE="$w"
    local rows; rows=$(wave_rows "$w" | awk -F'\t' '!seen[$4]++ {print $4"\t"$3}'); [ -n "$rows" ] || { echo "wave $w: no rows in $PLAN"; bad=1; continue; }
    local retired; retired=$(ledger_lines | jq -r 'select(.app=="" and .step=="retire" and .outcome=="ok") | .service' | sort -u)   # a retired standby has no secret any more: never a NO ROOT alarm
    if [ -n "$retired" ]; then while IFS=$'\t' read -r sg name; do say "   $name: RETIRED (standby deleted) -- not checked"; done < <(printf '%s\n' "$rows" | grep -F -f <(printf '%s\n' "$retired") || true)
      rows=$(printf '%s\n' "$rows" | grep -v -F -f <(printf '%s\n' "$retired") || true); [ -n "$rows" ] || continue; fi
    local n; n=$(printf '%s\n' "$rows" | wc -l | tr -d ' ')
    cmd=""; while IFS=$'\t' read -r sg name; do cmd="${cmd:+$cmd; }safe get secret/$sg:instance_name 2>&1 | sed 's/^/NC $sg /'"; done <<< "$rows"
    t0=$(date +%s); out=$(safe_x "$sr" "$cmd"); cmdlog SAFE "name-check wave $w: get x$n" "$?"; ms=$(( ($(date +%s)-t0)*1000 ))
    # the whole call must have answered: no keyed line at all, every answer an error, or every answer the same non-name text
    # (the VM shell failing identically per service) is a Vault/session/wrapper problem -- nothing recorded
    local ans=0 err=0 uns=0 seeds="" ins=0 mis=0 abs=0 none=0 seeded=0 exp same=1 first="" odd=0
    while IFS=$'\t' read -r sg name; do exp=$(nc_expected "$sg" "$name"); kind=$(nc_kind "$out" "$sg" "$exp"); text="${kind#*	}"; kind="${kind%%	*}"
      [ "$kind" = none ] || ans=$((ans+1)); [ "$kind" = error ] && err=$((err+1))
      case "$kind" in error|mismatch|empty) odd=$((odd+1)); if [ "$odd" = 1 ]; then first="$text"; elif [ "$text" != "$first" ]; then same=0; fi;; esac; done <<< "$rows"
    if [ "$ans" = 0 ] || [ "$err" = "$ans" ] || { [ "$odd" = "$ans" ] && [ "$ans" -ge 2 ] && [ "$same" = 1 ]; }; then
      echo "!! name-check wave $w: the safe call answered for $ans of $n services ($err errors, $odd with the same text) -- Vault session / SAFE_RUN problem, nothing recorded:"; printf '%s\n' "$out" | tail -5 | sed 's/^/   /'; bad=1; continue; fi
    while IFS=$'\t' read -r sg name; do exp=$(nc_expected "$sg" "$name"); kind=$(nc_kind "$out" "$sg" "$exp"); text="${kind#*	}"; kind="${kind%%	*}"
      local why=""; [ "$exp" = "$name" ] || why=" (renamed to standby per the ledger)"
      case "$kind" in
        insync) ins=$((ins+1)); ledger_add "$w" "$sg" "" name-check ok "$ms" "$sg instance_name=$exp (in sync)$why"; say "   $name: in sync ('$exp')";;
        unset) uns=$((uns+1)); seeds="${seeds:+$seeds
}$sg	$exp"; [ -n "$FIX" ] || { ledger_add "$w" "$sg" "" name-check fail "$ms" "$sg instance_name unset in Blacksmith's Vault (root present, no key) -- name-check --fix --wave $w seeds '$exp'"; say "   $name: UNSET (no instance_name in the broker's Vault) -- --fix seeds '$exp'"; };;
        absent) abs=$((abs+1)); ledger_add "$w" "$sg" "" name-check fail "$ms" "$sg no secret at secret/$sg -- wrong Vault behind SAFE_RUN, or not this broker's instance -- nothing written"; say "   !! $name: NO ROOT in the broker's Vault (${sg:0:8}) -- not this broker's instance, or SAFE_RUN reaches the wrong Vault; nothing written";;
        mismatch) mis=$((mis+1)); ledger_add "$w" "$sg" "" name-check fail "$ms" "$sg MISMATCH: broker holds '$text', expected '$exp'$why -- nothing written; check by hand"; say "   !! $name: MISMATCH -- the broker holds '$text', expected '$exp'; nothing written";;
        *) none=$((none+1)); ledger_add "$w" "$sg" "" name-check fail "$ms" "$sg no usable answer from safe ($kind): $(printf '%s' "$text" | cut -c1-120) -- nothing written"; say "   !! $name: no usable answer from safe ($kind) -- nothing written";;
      esac; done <<< "$rows"
    if [ -n "$FIX" ] && [ -n "$seeds" ]; then
      cmd=""; while IFS=$'\t' read -r sg exp; do cmd="${cmd:+$cmd; }safe set secret/$sg \"instance_name=$(safe_esc "$exp")\" 2>&1 | sed 's/^/NS $sg /'; safe get secret/$sg:instance_name 2>&1 | sed 's/^/NC $sg /'"; done <<< "$seeds"
      t0=$(date +%s); out=$(safe_x "$sr" "$cmd"); cmdlog SAFE "name-check wave $w: seed x$uns" "$?"; ms=$(( ($(date +%s)-t0)*1000 ))
      local sans=0; while IFS=$'\t' read -r sg exp; do kind=$(nc_kind "$out" "$sg" "$exp"); [ "${kind%%	*}" = none ] || sans=$((sans+1)); done <<< "$seeds"
      if [ "$sans" = 0 ]; then   # the seed call itself returned nothing keyed (wrapper died, session gone): whether the sets ran is unknown
        echo "!! name-check wave $w: the set+read-back call returned no answer for the $uns unset service(s) -- wrapper/session problem; re-run name-check --fix --wave $w:"; printf '%s\n' "$out" | tail -5 | sed 's/^/   /'
        while IFS=$'\t' read -r sg exp; do ledger_add "$w" "$sg" "" name-check fail "$ms" "$sg instance_name unset in Blacksmith's Vault; the seed call returned no answer (wrapper/session) -- re-run name-check --fix --wave $w"; done <<< "$seeds"
      else
      while IFS=$'\t' read -r sg exp; do kind=$(nc_kind "$out" "$sg" "$exp"); text="${kind#*	}"; kind="${kind%%	*}"
        if [ "$kind" = insync ]; then seeded=$((seeded+1)); ledger_add "$w" "$sg" "" name-check ok "$ms" "$sg instance_name=$exp (was unset; seeded, read back)"; say "   ${exp%-redis-standby}: seeded '$exp' (read back)"
        else ledger_add "$w" "$sg" "" name-check fail "$ms" "$sg instance_name=$exp -- set issued but the read-back did not return it ($kind): $(printf '%s' "$text" | cut -c1-120)"; say "   !! ${exp%-redis-standby}: seed read-back failed ($kind) -- re-run name-check --fix --wave $w after one reconciler cycle"; fi
      done <<< "$seeds"
      fi
    fi
    echo "name-check wave $w: $n services -- $ins in sync, $uns unset ($seeded seeded), $mis mismatch, $abs absent, $none unanswered"
    tot=$((tot+n)); tins=$((tins+ins)); tuns=$((tuns+uns)); tseed=$((tseed+seeded)); tmis=$((tmis+mis)); tabs=$((tabs+abs)); tnone=$((tnone+none))
    [ $((ins+seeded)) = "$n" ] || bad=1
  done
  local hint=""; if [ -z "$FIX" ] && [ "$tuns" != 0 ]; then hint="; --fix seeds them"; fi
  echo "name-check: $tot services -- $tins in sync, $tuns unset ($tseed seeded$hint), $tmis mismatch, $tabs absent, $tnone unanswered"
  [ "$tabs" = 0 ] || [ "$tabs" -lt "$tot" ] || echo "!! every service is absent from that Vault -- SAFE_RUN almost certainly reaches the wrong Vault (the env Vault instead of the broker's own); check runs/<env>/vault.conf"
  [ "$bad" = 0 ]
}

svc_arrays(){ unset VK SKIP JOBS PLANG SPACE CLEANED VNAME ACC SURVEY_FAIL SURVEY_CNT SURVEY_LAST; declare -gA VK SKIP JOBS PLANG SPACE CLEANED VNAME ACC SURVEY_FAIL SURVEY_CNT SURVEY_LAST; GATE_WAITS=0; GATE_SECS=0; }   # per wave (ISSUE_STOP is per RUN: cmd_provision / cmd_apply reset it)
# svc_create_accept <sg> <name> <vname> <space>: ONE CREATE AT A TIME AS BLACKSMITH SEES IT. CF answers the POST at
#   once and calls the broker later from a job worker; the instance's last_operation.state stays 'initial' until the
#   broker answered 202 -- and Blacksmith writes its index line inside Provision, before that 202 (SBX 2026-10-20:
#   4 creates issued back-to-back reached the broker together, one index line was lost -> a hollow Valkey). So the
#   next POST waits until this one's state has left 'initial' (seconds). The builds still overlap: nothing here
#   waits for a deploy. Past ACCEPT_TIMEOUT (or 3 listing errors in a row) no further create is issued this run
#   (ISSUE_STOP; the rest are recorded "not issued" and a re-run of provision creates them).
svc_create_accept(){
  local sg="$1" name="$2" vname="$3" sp="$4" start lj st bad=0; start=$(date +%s)
  while :; do
    if lj=$(cflist "/v3/service_instances?names=$vname&space_guids=$sp"); then bad=0
      st=$(printf '%s' "$lj" | jq -r '[.resources[]|select(.guid!="'"$sg"'")][0].last_operation.state // empty')
      case "$st" in initial|"") ;; *) ACC[$sg]=$(( $(date +%s)-start )); say "   broker accepted the create (${ACC[$sg]}s, now '$st')"; return 0;; esac
    else bad=$((bad+1)); st="listing $vname failed ${bad}x"
      [ "$bad" -ge 3 ] && { ISSUE_STOP="cannot tell whether the broker accepted $vname ($st) -- no further create issued; provision again later for the rest"; say "!! $name: $ISSUE_STOP"; return 1; }; fi
    [ $(( $(date +%s)-start )) -ge "$ACCEPT_TIMEOUT" ] && { ISSUE_STOP="create of $vname still '${st:-initial}' after ${ACCEPT_TIMEOUT}s (CF has not called the broker) -- no further create issued; provision again later for the rest"; say "!! $name: $ISSUE_STOP"; return 1; }
    sleep "$JOB_POLL"
  done
}
# --max-inflight N (DESIGN: hollow Valkeys, 2026-10-25): a create whose deploy task is still QUEUED on the director when
#   Blacksmith's hourly no-deployment sweep ticks loses its index line (CF then says "succeeded" for a Valkey that never
#   came). A task that has a worker is listed within seconds, so the rule is "never more creates alive than workers".
#   The count is CF's, not this run's: managed instances on the Valkey offering's plans whose create is still 'initial'
#   or 'in progress' -- this run's, a killed run's stragglers, anyone's (review 2026-10-25: a Ctrl-C-then-rerun must not
#   stack N on top of what is still deploying). One listing per poll; a failed listing counts as "unknown = full" (fail
#   closed), three in a row stop the run issuing (ISSUE_STOP, like the accept timeout); past INFLIGHT_TIMEOUT likewise.
#   Blacksmith's own batch jobs (stemcell upgrades) are not CF operations: leave them out of N by hand. Check-then-POST:
#   two runs (or a run and another operator) can both read N-1 and both POST -- the count is CF's, not a lock; one
#   provision at a time per director, and N below the free workers, is what makes it safe.
#   Unset = no cap (today's behaviour). GATE_* are per wave (svc_arrays); GATE_HALT ends the wave like any halt.
VK_PLANS=""; GATE_WAITS=0; GATE_SECS=0; GATE_N=""; GATE_HALT=""
inflight_count(){ GATE_N=""   # sets GATE_N; 1 when CF could not be asked (plans or instances listing failed)
  if [ -z "$VK_PLANS" ]; then local pj; pj=$(cflist "/v3/service_plans?service_offering_names=valkey&per_page=200") || return 1
    printf '%s' "$pj" | jq -e '.pagination.next == null' >/dev/null 2>&1 || return 1   # more pages than one = not counted = fail closed
    VK_PLANS=$(printf '%s' "$pj" | jq -r '[.resources[].guid]|join(",")' 2>/dev/null); [ -n "$VK_PLANS" ] || return 1; fi
  local lj; lj=$(cflist "/v3/service_instances?type=managed&service_plan_guids=$VK_PLANS&per_page=5000") || return 1
  printf '%s' "$lj" | jq -e '.pagination.next == null' >/dev/null 2>&1 || return 1   # per_page=5000 is CF's maximum; a second page would mean an undercount
  GATE_N=$(printf '%s' "$lj" | jq -r '[.resources[]|select(.last_operation.type=="create" and (.last_operation.state=="initial" or .last_operation.state=="in progress"))]|length' 2>/dev/null)
  [[ "$GATE_N" =~ ^[0-9]+$ ]] || { GATE_N=""; return 1; }; }
inflight_gate(){ [ -n "${MAXINFLIGHT:-}" ] || return 0
  local t0 said="" bad=0; t0=$(date +%s)
  while :; do
    if inflight_count; then bad=0; [ "$GATE_N" -lt "$MAXINFLIGHT" ] && { [ -z "$said" ] || GATE_SECS=$((GATE_SECS + $(date +%s) - t0)); return 0; }
    else bad=$((bad+1)); [ "$bad" -ge 3 ] && { ISSUE_STOP="cannot count the creates in progress (listing failed ${bad}x; --max-inflight $MAXINFLIGHT) -- no further create issued; provision again later for the rest"; say "!! $ISSUE_STOP"; return 1; }; fi
    halt_check || { GATE_HALT=1; return 1; }
    [ $(( $(date +%s)-t0 )) -ge "$INFLIGHT_TIMEOUT" ] && { ISSUE_STOP="${GATE_N:-?} create(s) still in progress after ${INFLIGHT_TIMEOUT}s (--max-inflight $MAXINFLIGHT) -- no further create issued; provision again later for the rest"; say "!! $ISSUE_STOP"; GATE_SECS=$((GATE_SECS + $(date +%s) - t0)); return 1; }
    [ -n "$said" ] || { say "   --max-inflight $MAXINFLIGHT: ${GATE_N:-?} create(s) in progress on the Valkey plans -- next create waits"; said=1; GATE_WAITS=$((GATE_WAITS+1)); }
    sleep "$JOB_POLL"; done; }
# svc_create_issue <sg> <name> <space> <plan> <vname>: plan lookup, leftover rules on <vname>, POST (waited by
#   svc_create_wait). <vname> is <name> on cutover day or <name>-valkey-staged from provision (note: "(staged").
#   Outcome: JOBS (issued) | VK (adopted, ledger ok) | SKIP (ledger create-valkey fail).
svc_create_issue(){
  local sg="$1" name="$2" sp="$3" plan="$4" vname="$5" lj n pg lg lst lpl tag
  tag="plan $plan"; [ "$vname" = "$name" ] || tag="staged, plan $plan"
  SPACE[$sg]=$sp; VNAME[$sg]=$vname
  # after ISSUE_STOP nothing that reaches the broker is issued (no POST, and no leftover DELETE either: a deprovision
  # racing the stuck create's Provision is the SBX trigger); an existing valkey is still adopted below
  issue_blocked(){ [ -n "${ISSUE_STOP:-}" ] || return 1; ledger_add "$WAVE" "$sg" "" create-valkey fail 0 "not issued: $ISSUE_STOP"; SKIP[$sg]=1; say "!! $name: create not issued -- ${ISSUE_STOP%% -- *}"; }
  lj=$(cflist "/v3/service_plans?names=$plan&service_offering_names=valkey&space_guids=$sp&available=true") || { ledger_add "$WAVE" "$sg" "" create-valkey fail 0 "API error listing valkey plan '$plan'"; SKIP[$sg]=1; say "!! $name: cannot list valkey plans"; return; }
  n=$(printf '%s' "$lj" | jq -r '.resources|length'); pg=$(printf '%s' "$lj" | jq -r '.resources[0].guid // empty')
  [ "$n" = 1 ] || { ledger_add "$WAVE" "$sg" "" create-valkey fail 0 "valkey plan '$plan': $n match(es) in the space"; SKIP[$sg]=1; say "!! $name: valkey plan '$plan' -> $n match(es) -- skipped"; return; }
  PLANG[$sg]=$pg
  # leftover under the target name? (a previous create failed, or completed after the process died)
  lj=$(cflist "/v3/service_instances?names=$vname&space_guids=$sp") || { ledger_add "$WAVE" "$sg" "" create-valkey fail 0 "API error listing instances named $vname"; SKIP[$sg]=1; return; }
  lg=$(printf '%s' "$lj" | jq -r '.resources[]|select(.guid!="'"$sg"'")|.guid' | head -1)
  if [ -n "$lg" ]; then
    lst=$(printf '%s' "$lj" | jq -r '.resources[]|select(.guid=="'"$lg"'")|"\(.last_operation.type) \(.last_operation.state)"'); lpl=$(printf '%s' "$lj" | jq -r '.resources[]|select(.guid=="'"$lg"'")|.relationships.service_plan.data.guid')
    if [ "$lst" = "create succeeded" ] && [ "$lpl" = "$pg" ]; then
      VK[$sg]=$lg; ledger_add "$WAVE" "$sg" "" create-valkey ok 0 "valkey $lg as $vname ($tag; adopted: already existed)"; printf '%s\t%s\t%s\n' "$sg" "$lg" "$vname" >> "$RUN/wave-$WAVE.guids"; say "$name: valkey already exists as $vname (${lg:0:8}) -- adopted"; return
    elif [ "$lst" = "create failed" ]; then
      issue_blocked && return
      say "$name: deleting failed leftover ${lg:0:8} ($lst)"
      if cfreq DELETE "/v3/service_instances/$lg" && { [ -z "$R_JOB" ] || job_wait "$R_JOB" "$BIND_TIMEOUT"; }; then CLEANED[$sg]="deleted failed leftover $lg first"
      else ledger_add "$WAVE" "$sg" "" create-valkey fail 0 "cannot delete failed leftover $lg: $R_ERR"; SKIP[$sg]=1; return; fi
    else ledger_add "$WAVE" "$sg" "" create-valkey fail 0 "name $vname taken by $lg ($lst, plan $lpl) -- not ours to touch"; SKIP[$sg]=1; say "!! $name: name $vname taken by ${lg:0:8} ($lst) -- skipped"; return; fi
  fi
  issue_blocked && return
  inflight_gate || { issue_blocked && return; [ -z "$GATE_HALT" ] || { ledger_add "$WAVE" "$sg" "" create-valkey fail 0 "not issued: halted (STOP / Ctrl-C) while waiting in the --max-inflight gate"; SKIP[$sg]=1; say "!! $name: create not issued -- halted in the gate"; }; return; }   # SKIP: svc_names_back puts its name back (apply renamed it first)
  if cfreq POST "/v3/service_instances" "{\"type\":\"managed\",\"name\":\"$vname\",\"relationships\":{\"space\":{\"data\":{\"guid\":\"$sp\"}},\"service_plan\":{\"data\":{\"guid\":\"$pg\"}}}}" && [ -n "$R_JOB" ]; then
    JOBS[$sg]="$R_JOB $(date +%s)"; say "$name: valkey create issued as $vname ($tag) -> $R_JOB"
    svc_create_accept "$sg" "$name" "$vname" "$sp" || true   # the issued create is still waited for; only the NEXT ones are held back
  else ledger_add "$WAVE" "$sg" "" create-valkey fail 0 "${R_ERR:-no job in response}"; SKIP[$sg]=1; say "!! $name: create failed: ${R_ERR:-no job}"; fi
}
# svc_create_wait: wait for every issued create, then assert name<->guid<->plan. The Valkey's guid is
#   the FIRST guid in the note (svc_note_guid); any cleanup text comes after it.
svc_create_wait(){
  local sg name vname job t1 lj n vg vp plan tag
  for sg in "${!JOBS[@]}"; do
    name=$(printf '%s\n' "$ROWS" | awk -F'\t' -v s="$sg" '$4==s {print $3; exit}'); plan=$(printf '%s\n' "$ROWS" | awk -F'\t' -v s="$sg" '$4==s {print $7; exit}')
    vname="${VNAME[$sg]}"; job="${JOBS[$sg]% *}"; t1="${JOBS[$sg]#* }"; tag="plan $plan"; [ "$vname" = "$name" ] || tag="staged, plan $plan"
    say "$name: waiting for valkey deploy ($job, up to ${CREATE_TIMEOUT}s)"
    if job_wait "$job" "$CREATE_TIMEOUT"; then
      lj=$(cflist "/v3/service_instances?names=$vname&space_guids=${SPACE[$sg]}") || { ledger_add "$WAVE" "$sg" "" create-valkey fail $(( ($(date +%s)-t1)*1000 )) "job done but listing $vname failed (API error) -- the next provision adopts it once listed"; SKIP[$sg]=1; say "!! $name: create done but the listing failed (API error) -- skipped; provision again adopts it"; continue; }
      n=$(printf '%s' "$lj" | jq -r '.resources|length' 2>/dev/null)
      vg=$(printf '%s' "$lj" | jq -r '.resources[0].guid // empty'); vp=$(printf '%s' "$lj" | jq -r '.resources[0].relationships.service_plan.data.guid // empty')
      if [ "$n" = 1 ] && [ "$vg" != "$sg" ] && [ "$vp" = "${PLANG[$sg]}" ]; then
        VK[$sg]=$vg; ledger_add "$WAVE" "$sg" "" create-valkey ok $(( ($(date +%s)-t1)*1000 )) "valkey $vg as $vname ($tag${ACC[$sg]:+; broker accepted after ${ACC[$sg]}s}${CLEANED[$sg]:+; ${CLEANED[$sg]}})"
        printf '%s\t%s\t%s\n' "$sg" "$vg" "$vname" >> "$RUN/wave-$WAVE.guids"; say "$name: valkey ready as $vname (${vg:0:8})"
      else ledger_add "$WAVE" "$sg" "" create-valkey fail $(( ($(date +%s)-t1)*1000 )) "job done but assert failed: $n instance(s) named $vname, guid ${vg:-none}, plan ${vp:-none}"; SKIP[$sg]=1; say "!! $name: post-create assert failed -- skipped"; fi
    else ledger_add "$WAVE" "$sg" "" create-valkey fail $(( ($(date +%s)-t1)*1000 )) "$R_ERR"; SKIP[$sg]=1; say "!! $name: valkey create FAILED: $R_ERR -- skipped${vname:+ }$([ "$vname" = "$name" ] && echo "(the redis gets its name back at the end of this step)")"; fi
  done
}
# svc_rename_staged <sg> <name>: the staged Valkey (VK) takes the production name; 1 (+SKIP) when it cannot
svc_rename_staged(){
  local sg="$1" name="$2" vk="${VK[$sg]}" stn vj vn t0; stn=$(staged_name "$name")
  vj=$(cfx "/v3/service_instances/$vk" 2>/dev/null); cf_json_ok "$vj" || { ledger_add "$WAVE" "$sg" "" drift fail 0 "GET staged valkey $vk: $(printf '%s' "$vj" | jq -r '.errors[0].detail // "no JSON"' 2>/dev/null)"; SKIP[$sg]=1; say "!! $name: staged valkey ${vk:0:8} unreadable -- skipped"; return 1; }
  vn=$(printf '%s' "$vj" | jq -r .name)
  if [ "$vn" = "$name" ]; then   # a run died after the PATCH and before its ledger line: record it, and sync the broker's copy now
    [ -n "$(ledger_done "$sg" "" rename-valkey)" ] || { ledger_add "$WAVE" "$sg" "" rename-valkey ok 0 "$stn -> $name (found already renamed)"; name_sync "$sg" "$vk" "$name" "$stn"; }; return 0; fi
  [ "$vn" = "$stn" ] || { ledger_add "$WAVE" "$sg" "" drift fail 0 "staged valkey $vk is named '$vn', expected '$stn'"; SKIP[$sg]=1; say "!! $name: staged valkey is named '$vn' -- skipped"; return 1; }
  local vst; vst=$(printf '%s' "$vj" | jq -r '.last_operation.state')
  [ "$vst" = succeeded ] || { ledger_add "$WAVE" "$sg" "" drift fail 0 "staged valkey $vk last_operation=$(printf '%s' "$vj" | jq -r '.last_operation.type') $vst"; SKIP[$sg]=1; say "!! $name: staged valkey last operation is '$vst' -- skipped"; return 1; }
  t0=$(date +%s)
  if cfreq PATCH "/v3/service_instances/$vk" "{\"name\":\"$name\"}" && { [ -z "$R_JOB" ] || job_wait "$R_JOB" "$BIND_TIMEOUT"; }; then
    ledger_add "$WAVE" "$sg" "" rename-valkey ok $(( ($(date +%s)-t0)*1000 )) "$stn -> $name"; say "$name: staged valkey renamed -> $name (${vk:0:8})"; name_sync "$sg" "$vk" "$name" "$stn"; return 0
  else ledger_add "$WAVE" "$sg" "" rename-valkey fail $(( ($(date +%s)-t0)*1000 )) "$R_ERR"; SKIP[$sg]=1; say "!! $name: staged valkey rename failed: $R_ERR -- skipped (redis is $name-redis-standby, valkey still $stn)"; return 1; fi
}

# svc_names_back: a service given up on (drift, failed rename/create/copy) after its Redis took the standby name gets its
#   names back, or every app of it that restarts later (a multi-bound app: by its OTHER service's step) fails to find it
svc_names_back(){
  local sg name
  while IFS=$'\t' read -r sg name; do
    [ -n "${SKIP[$sg]:-}" ] && [ -n "$(ledger_done "$sg" "" rename-standby)" ] || continue
    say "!! $name: skipped after the rename -- names back"; rollback_names "$sg" "$name" "${VK[$sg]:-}" || true   # vk looked up from the ledger when unset
  done < <(printf '%s\n' "$ROWS" | awk -F'\t' '!seen[$4]++ {print $4"\t"$3}')
}
apply_services(){
  svc_arrays
  local sg name sorg ssp plan flags std j cur t0 sp halted=""
  while IFS=$'\t' read -r sg name sorg ssp plan flags; do
    halt_check || { halted=1; break; }   # the creates already issued are still waited for below (an abandoned create is a leftover the next run must adopt)
    std="${name}-redis-standby"
    j=$(cfx "/v3/service_instances/$sg" 2>/dev/null); cf_json_ok "$j" || { ledger_add "$WAVE" "$sg" "" drift fail 0 "GET service: $(printf '%s' "$j" | jq -r '.errors[0].detail // "no JSON"' 2>/dev/null)"; SKIP[$sg]=1; say "!! $name: cannot read instance $sg -- skipped"; continue; }
    cur=$(printf '%s' "$j" | jq -r .name); sp=$(printf '%s' "$j" | jq -r '.relationships.space.data.guid'); SPACE[$sg]=$sp
    # -- rename-standby (+ name-sync of Blacksmith's copy)
    if [ -n "$(ledger_done "$sg" "" rename-standby)" ]; then
      [ "$cur" = "$std" ] || { ledger_add "$WAVE" "$sg" "" drift fail 0 "ledger: renamed; CF name is '$cur'"; SKIP[$sg]=1; say "!! $name: drift (CF name '$cur') -- skipped"; continue; }
    elif [ "$cur" = "$std" ]; then   # a run died after the PATCH and before its ledger line (the guid is the plan's Redis): record it, sync the broker's copy
      ledger_add "$WAVE" "$sg" "" rename-standby ok 0 "$name -> $std (found already renamed)"; say "$name: already named $std -- recorded"; name_sync "$sg" "$sg" "$std" "$name"
    else
      [ "$cur" = "$name" ] || { ledger_add "$WAVE" "$sg" "" drift fail 0 "expected name '$name', CF has '$cur'"; SKIP[$sg]=1; say "!! $name: guid $sg is named '$cur' -- skipped"; continue; }
      t0=$(date +%s)
      if cfreq PATCH "/v3/service_instances/$sg" "{\"name\":\"$std\"}" && { [ -z "$R_JOB" ] || job_wait "$R_JOB" "$BIND_TIMEOUT"; }; then
        ledger_add "$WAVE" "$sg" "" rename-standby ok $(( ($(date +%s)-t0)*1000 )) "$name -> $std"; say "$name: renamed -> $std"; name_sync "$sg" "$sg" "$std" "$name"
      else ledger_add "$WAVE" "$sg" "" rename-standby fail $(( ($(date +%s)-t0)*1000 )) "$R_ERR"; SKIP[$sg]=1; say "!! $name: rename failed: $R_ERR -- skipped"; continue; fi
    fi
    # -- the Valkey: provisioned ahead (staged -> rename to <name>), already created, or create now (waited below)
    if [ -n "$(ledger_done "$sg" "" create-valkey)" ]; then
      VK[$sg]=$(svc_note_guid "$sg"); [ -n "${VK[$sg]}" ] || { ledger_add "$WAVE" "$sg" "" drift fail 0 "create-valkey recorded but no guid in its note"; SKIP[$sg]=1; continue; }
      if [ -n "$(svc_staged "$sg")" ]; then svc_rename_staged "$sg" "$name" || continue
      else local vj vn; vj=$(cfx "/v3/service_instances/${VK[$sg]}" 2>/dev/null); cf_json_ok "$vj" || { ledger_add "$WAVE" "$sg" "" drift fail 0 "GET valkey ${VK[$sg]}: $(printf '%s' "$vj" | jq -r '.errors[0].detail // "no JSON"' 2>/dev/null)"; SKIP[$sg]=1; say "!! $name: valkey ${VK[$sg]:0:8} unreadable -- skipped"; continue; }
        vn=$(printf '%s' "$vj" | jq -r .name)
        if [ "$vn" = "$(staged_name "$name")" ]; then   # renamed back by a rollback whose ledger line is missing (killed, or a rename that finished after its timeout)
          ledger_add "$WAVE" "$sg" "" rename-valkey undone 0 "$name -> $vn (found renamed back, ledger line missing)"; svc_rename_staged "$sg" "$name" || continue
        elif [ "$vn" != "$name" ]; then ledger_add "$WAVE" "$sg" "" drift fail 0 "valkey ${VK[$sg]} is named '$vn', expected '$name'"; SKIP[$sg]=1; say "!! $name: valkey is named '$vn' -- skipped"; continue
        else say "$name: valkey already created (${VK[$sg]:0:8})"; fi
      fi
      continue
    fi
    svc_create_issue "$sg" "$name" "$sp" "$plan" "$name"
    [ -z "$GATE_HALT" ] || { halted=1; break; }   # a halt inside the --max-inflight gate: this service's names go back below, the wave halts
  done < <(printf '%s\n' "$ROWS" | awk -F'\t' '!seen[$4]++ {print $4"\t"$3"\t"$5"\t"$6"\t"$7"\t"$12}')
  svc_create_wait
  [ -z "$halted" ] || { say "!! halted: the issued creates were waited for; names of the services given up on go back; the rest resumes with apply"; svc_names_back; return 1; }
  # -- copy-data for datastore services
  while IFS=$'\t' read -r sg name flags; do
    [ -n "${SKIP[$sg]:-}" ] && continue; case ",$flags," in *,datastore,*) ;; *) continue;; esac
    [ -n "$(ledger_done "$sg" "" copy-data)" ] && continue
    halt_check || return 1; t0=$(date +%s)
    if [ -x "$RUN/copy-data.sh" ] || [ -s "$RUN/copy-data.sh" ]; then
      say "$name: copy-data hook: bash $RUN/copy-data.sh $sg ${VK[$sg]} $name"
      if bash "$RUN/copy-data.sh" "$sg" "${VK[$sg]}" "$name" >> "$RUN/copy-data-$WAVE.log" 2>&1; then ledger_add "$WAVE" "$sg" "" copy-data ok $(( ($(date +%s)-t0)*1000 )) "hook ok"
      else ledger_add "$WAVE" "$sg" "" copy-data fail $(( ($(date +%s)-t0)*1000 )) "hook exit $? (see copy-data-$WAVE.log)"; SKIP[$sg]=1; say "!! $name: copy-data hook failed -- skipped"; fi
    elif have_tty; then   # NOT -t 0: this loop's stdin is the process substitution below
      echo "   $name: DATA COPY needed: ${name}-redis-standby ($sg) -> $name (${VK[$sg]}) -- SESSION-COMMANDS 8c (replication / MIGRATE / DUMP-RESTORE)"
      printf '   type done when the copy is complete, skip to leave the service for later: '; a=$(ask)
      if [ "$a" = done ]; then ledger_add "$WAVE" "$sg" "" copy-data ok $(( ($(date +%s)-t0)*1000 )) "manual, confirmed by $OP"
      else ledger_add "$WAVE" "$sg" "" copy-data blocked 0 "operator deferred"; SKIP[$sg]=1; fi
    else ledger_add "$WAVE" "$sg" "" copy-data blocked 0 "no copy-data.sh hook and no terminal"; SKIP[$sg]=1; say "!! $name: copy-data needs a hook or a terminal -- skipped"; fi
  done < <(printf '%s\n' "$ROWS" | awk -F'\t' '{ if ($12 ~ /datastore/) ds[$4]=1; n[$4]=$3 } END { for (s in ds) print s"\t"n[s]"\t"(ds[s]?"datastore":"") }')
  svc_names_back
  return 0
}

# ---- survey (apply --survey, non-production only): a restart/verify failure is kept as evidence instead of ending the
#   service at once. The failed app is LEFT AS IT IS (crash-looping): during the apps phase the Redis carries the standby
#   name, so a per-app restore would hand a by-name app '<name>-redis-standby' (SBX wave 6). The service's other apps are
#   still bound, restarted and verified, each with its own verdict; the service rolls back (rollback_service, names first)
#   once its last app of the wave has been tried, at once after --survey-max failed apps (default 3), or when the wave
#   halts/stops (survey_flush: nothing pending may outlive the run, its names are swapped). No new ledger event: the
#   deferred rollback is an ordinary 'rollback' line whose cause starts "survey: K of N bound apps in the plan failed: ..." (N = the
#   service's apps the tool restarts, team-action apps excluded, apps not tried this run included) -- never "; "
#   inside it (every reader splits the note on "; " and reads the last segment). Datastore services are never surveyed:
#   their siblings would write to the Valkey for longer and the rollback discards those writes. Surveyed failures do not
#   count toward the circuit breaker (three siblings with the same library must not stop the wave); bind/unbind failures
#   still do and still roll back at once. The failed app's recent log goes to $RUN/survey/wave-N-<guid8>.log, read from
#   log-cache by GUID (cf logs needs a cf target); SURVEY_LOGS_CMD=<cmd> replaces that read (the harness; <cmd> <guid>).
svc_datastore(){ printf '%s\n' "$ROWS" | awk -F'\t' -v s="$1" '$4==s && $12 ~ /(^|,)datastore(,|$)/ {f=1} END {print (f ? "datastore" : "")}'; }   # any row of the service
svc_napps(){ printf '%s\n' "$ROWS" | awk -F'\t' -v s="$1" '$4==s && $12 !~ /(^|,)no-binding:/ && !seen[$9]++ {n++} END {print n+0}'; }   # the apps the tool restarts (team-action apps are not tried)
survey_init(){ # SURVEY_LAST[sg] = position (1-based, the apps loop order = first appearance of the app guid) of the service's last app
  [ -n "$SURVEY" ] || return 0; local sg pos
  while IFS=$'\t' read -r sg pos; do SURVEY_LAST[$sg]=$pos; done < <(printf '%s\n' "$ROWS" | awk -F'\t' '{ if (!($9 in pos)) pos[$9]=++i; if (pos[$9] > last[$4]) last[$4]=pos[$9] } END { for (s in last) print s"\t"last[s] }')
}
survey_logs(){ # survey_logs <app guid> <out file> -> "ok N lines" | "ERR <why>" on stdout (callers use $(...): never a global)
  local ag="$1" out="$2" tmp="$2.tmp" rc=0; mkdir -p "$(dirname "$out")" 2>/dev/null || { echo "ERR cannot create $(dirname "$out")"; return 1; }
  if [ -n "${SURVEY_LOGS_CMD:-}" ]; then $SURVEY_LOGS_CMD "$ag" > "$tmp" 2> "$tmp.err" || rc=$?
  else   # log-cache, by GUID: the loggregator v2 envelopes of GET /api/v1/read/<guid> (what cf logs --recent reads)
    local root lc tok url; root=$(cfx "/" 2>/dev/null); lc=$(printf '%s' "$root" | jq -r '.links.log_cache.href // empty' 2>/dev/null)
    [ -n "$lc" ] || { echo "ERR cf curl / has no log_cache link ($(printf '%s' "$root" | jq -r '.errors[0].detail // "no JSON"' 2>/dev/null | tr -d '\n' | head -c 100))"; rm -f "$tmp" "$tmp.err"; return 1; }
    tok=$($TMO "$CF" oauth-token 2>/dev/null | tr -d '\r\n'); [ -n "$tok" ] || { echo "ERR cf oauth-token gave nothing"; rm -f "$tmp" "$tmp.err"; return 1; }
    url="${lc%/}/api/v1/read/$ag?envelope_types=LOG&limit=200&descending=true"
    curl -sS --max-time 20 -H "Authorization: $tok" "$url" > "$tmp.json" 2> "$tmp.err" || rc=$?
    [ "$rc" = 60 ] && { rc=0; curl -sSk --max-time 20 -H "Authorization: $tok" "$url" > "$tmp.json" 2> "$tmp.err" || rc=$?; }   # the cf login of these bastions skips TLS verification too
    if [ "$rc" = 0 ]; then
      if jq -e '.envelopes' "$tmp.json" > /dev/null 2>&1; then   # newest first from the API; printed oldest first, payloads are base64
        # the raw ns timestamp leads each line as the sort key (todate is per second: sorting on it alone scrambled a stack
        # trace alphabetically within one second -- review 2026-12-06), stable numeric sort, then cut off
        jq -r '.envelopes.batch[]? | select(.log != null) | "\(.timestamp) \(.timestamp|tonumber/1e9|floor|todate) [\(.tags.source_type // "-")/\(.instance_id // "-")] \(.log.type // "-") \(.log.payload // "")"' "$tmp.json" 2>> "$tmp.err" | sort -n -s -k1,1 \
          | while IFS=' ' read -r _ ts src typ pl; do printf '%s %s %s %s\n' "$ts" "$src" "$typ" "$(printf '%s' "$pl" | base64 --decode 2>/dev/null | tr -d '\r')"; done > "$tmp" 2>> "$tmp.err" || rc=$?
      else rc=1; printf 'log-cache answered: %s\n' "$(head -c 160 "$tmp.json" | tr -d '\n')" > "$tmp.err"; fi
    fi
    rm -f "$tmp.json"
  fi
  if [ "$rc" != 0 ]; then echo "ERR $(tr -d '\n' < "$tmp.err" 2>/dev/null | tail -c 160)"; rm -f "$tmp" "$tmp.err"; return 1; fi
  local n; n=$(wc -l < "$tmp" | tr -d ' ')
  [ "$n" != 0 ] || { echo "ERR log-cache has no lines for this app (nothing retained, or no access to its logs)"; rm -f "$tmp" "$tmp.err"; return 1; }   # an empty file would pass for a capture
  mv "$tmp" "$out"; rm -f "$tmp.err"; echo "ok $n lines"
}
survey_rollback(){ # survey_rollback <sg> [why]: the deferred rollback of a surveyed service, then SKIP it (its later apps are left on the redis)
  local sg="$1" name k n; name=$(printf '%s\n' "$ROWS" | awk -F'\t' -v s="$sg" '$4==s {print $3; exit}')
  k="${SURVEY_CNT[$sg]:-0}"; n=$(svc_napps "$sg")
  say "!! SURVEY $name ($(printf '%s' "$sg" | cut -c1-8)): $k of $n bound apps in the plan failed -- ${2:-its last app of the wave has been tried}; rolling it back now"
  rollback_service "$sg" "$name" "${VK[$sg]:-}" "survey: $k of $n bound apps in the plan failed: ${SURVEY_FAIL[$sg]:-}"
  [ -n "${SKIP[$sg]:-}" ] || SKIP[$sg]=1; unset "SURVEY_FAIL[$sg]"
}
survey_pending(){ # survey_pending <sg> -> 0 when the service still awaits its survey rollback; a service rolled back meanwhile by a bind/unbind failure is forgotten (its surveyed lines stay in the ledger)
  [ -n "${SURVEY_FAIL[$1]:-}" ] || return 1
  [ -z "${SKIP[$1]:-}" ] || { say "   survey: $(printf '%s\n' "$ROWS" | awk -F'\t' -v s="$1" '$4==s {print $3; exit}') was rolled back by a bind/unbind failure -- its surveyed apps: ${SURVEY_FAIL[$1]}"; unset "SURVEY_FAIL[$1]"; return 1; }
}
survey_settle(){ # survey_settle <loop index>: roll back every pending surveyed service whose last app came before this iteration
  [ -n "$SURVEY" ] || return 0; local sg
  for sg in "${!SURVEY_FAIL[@]}"; do survey_pending "$sg" || continue; [ "${SURVEY_LAST[$sg]:-0}" -lt "$1" ] && survey_rollback "$sg"; done; return 0
}
survey_flush(){ # survey_flush [why]: the wave ends, halts or stops -- nothing pending may outlive it
  [ -n "$SURVEY" ] || return 0; local sg
  for sg in "${!SURVEY_FAIL[@]}"; do survey_pending "$sg" || continue; survey_rollback "$sg" "${1:-the wave ends}"; done; return 0
}
survey_fail(){ # survey_fail <app guid> <app> <restart|verify> <error>: the survey's answer to a failed app (reads svc_ok2 and svcs of apply_apps).
  #   Returns 1 when a service of the app took the immediate path (datastore): the caller then counts it toward the breaker as today.
  local ag="$1" app="$2" kind="$3" err="$4" sg name lref r imm="" cap="${SURVEY_MAX:-3}" f="survey/wave-$WAVE-$(printf '%s' "$ag" | cut -c1-8).log"
  r=$(survey_logs "$ag" "$RUN/$f" | sed 's/; /, /g')   # the cause is split on "; " by every reader: none of it may carry one
  case "$r" in "ok "*) lref="log $f (${r#ok })"; say "   survey: recent log of $app saved: $RUN/$f (${r#ok })";; *) lref="log capture failed: ${r#ERR }"; say "   !! survey: log capture of $app failed: ${r#ERR }";; esac
  for sg in $svc_ok2; do name=$(printf '%s\n' "$svcs" | awk -F'\t' -v s="$sg" '$1==s {print $2}')
    if [ -n "$(svc_datastore "$sg")" ]; then say "   survey: $name is a DATASTORE service -- not surveyed, rolled back now"; rollback_service "$sg" "$name" "${VK[$sg]}" "$kind of $app failed: $err"; SKIP[$sg]=1; imm=1; continue; fi
    SURVEY_FAIL[$sg]="${SURVEY_FAIL[$sg]:+${SURVEY_FAIL[$sg]}, }$app ($kind, $lref)"; SURVEY_CNT[$sg]=$(( ${SURVEY_CNT[$sg]:-0} + 1 ))
    if [ "${SURVEY_CNT[$sg]}" -ge "$cap" ]; then survey_rollback "$sg" "the cap of $cap failed apps is reached"; SKIP[$sg]=survey-cap
    else say "   survey: $app left as it is; $name goes on with its other apps (${SURVEY_CNT[$sg]} of max $cap failed) and rolls back after its last app"; fi
  done
  [ -z "$imm" ]
}

apply_apps(){
  local ag app aflags st inst t0 fails=0 sg name vk bg last did survey_i=0
  survey_init
  while IFS=$'\t' read -r ag app aflags; do
    halt_check || { survey_flush "the wave halts"; return 1; }
    [ -z "$SURVEY" ] || { survey_i=$((survey_i+1)); survey_settle "$survey_i"; }
    local svcs; svcs=$(printf '%s\n' "$ROWS" | awk -F'\t' -v a="$ag" '$9==a {print $4"\t"$3}')
    case ",$aflags," in *,no-binding:*)
      while IFS=$'\t' read -r sg name; do [ -n "$(ledger_done "$sg" "$ag" team-action)" ] || ledger_add "$WAVE" "$sg" "$ag" team-action ok 0 "no binding (${aflags##*no-binding:}): team updates env/UPS/config to the valkey"; done <<< "$svcs"
      say "$app: SKIP (no binding, team action)"; continue;; esac
    st=$(cfx "/v3/apps/$ag" 2>/dev/null | jq -r '.state // empty' 2>/dev/null)
    [ -n "$st" ] || { say "!! $app: cannot read app $ag -- skipped"; while IFS=$'\t' read -r sg name; do ledger_add "$WAVE" "$sg" "$ag" drift fail 0 "GET app failed"; done <<< "$svcs"; continue; }
    local allv=1 sgx nsv=0; while IFS=$'\t' read -r sgx _; do [ -n "${SKIP[$sgx]:-}" ] && continue   # verified on EVERY wave service of the app (a neighbour may have been rolled back since)
      nsv=$((nsv+1)); { [ -n "$(ledger_done "$sgx" "$ag" verify)" ] && [ "$(app_last "$sgx" "$ag")" = verify ]; } || allv=""; done <<< "$svcs"
    [ "$nsv" -gt 0 ] || allv=""   # every wave service of the app skipped: not "verified" -- the bind loop below says so per service
    if [ -n "$allv" ]; then say "== $app (${ag:0:8}) already verified (ledger) -- skipped"; continue; fi
    # a wave service given up on whose Redis STILL carries the standby name (its names-back failed: NAMES-STUCK) -- the app
    # is not touched: restarted for its other service it would look for <name> and find nothing (SBX wave 6 shape;
    # review 2026-10-21, defect 2). Recorded 'bind-valkey blocked' under its other services; apply redoes it once the
    # stuck service was rolled back (rollback --service puts the names back).
    local stuck="" nmx; while IFS=$'\t' read -r sgx nmx; do [ -n "${SKIP[$sgx]:-}" ] && [ "$(ledger_last_rename "$sgx" rename-standby)" = ok ] && stuck="${stuck:+$stuck, }$nmx"; done <<< "$svcs"
    if [ -n "$stuck" ]; then
      while IFS=$'\t' read -r sg name; do [ -n "${SKIP[$sg]:-}" ] || ledger_add "$WAVE" "$sg" "$ag" bind-valkey blocked 0 "not touched: ${stuck%%,*} is name-stuck (its redis still carries the standby name; a restart would not find it) -- rollback --wave $WAVE --service ${stuck%%,*}, then apply again"; done <<< "$svcs"
      say "== $app (${ag:0:8}) BLOCKED: $stuck name-stuck (redis still *-redis-standby) -- not bound, not restarted; rollback --wave $WAVE --service ${stuck%%,*} first, then apply again"; continue; fi
    # never guess the instance count: a multi-instance app would lose its rolling restart (review 2026-10-21, defect 3)
    inst=$(cfx "/v3/apps/$ag/processes/web" 2>/dev/null | jq -r '.instances // empty' 2>/dev/null)
    case "$inst" in ''|*[!0-9]*) if [ "$st" != STOPPED ]; then say "!! $app: cannot read its instance count (${inst:-no answer}) -- skipped, nothing changed"; while IFS=$'\t' read -r sg name; do [ -n "${SKIP[$sg]:-}" ] || ledger_add "$WAVE" "$sg" "$ag" drift fail 0 "GET processes/web: instance count unknown (${inst:-no answer}) -- not guessed"; done <<< "$svcs"; continue; fi; inst=0;; esac
    # broken BEFORE the wave (see restart_kind)? Decided ONCE per wave, over ALL wave services of the app: a REAL restart
    # recorded for any pair (the tool restarted it: its process holds the valkey env) -> not broken, restart+verify path;
    # else a rollback that restarted it (rollback_restarted) -> the live stats decide again; else the recorded "broken r/n"
    # holds (a team fix between two runs must not flip the app, row 8); else the live stats now. ERR = no decision.
    local broken="" kreal="" klive="" kbroken="" kx s_
    while IFS=$'\t' read -r sgx _; do kx=$(restart_kind "$sgx" "$ag")
      case "$kx" in real) kreal=1;; "broken "*) kbroken="${kx#broken }";; stopped) ;; "") [ "$(rollback_restarted "$sgx" "$ag")" = true ] && klive=1;; esac; done <<< "$svcs"
    if [ "$st" = STARTED ]; then
      if [ -n "$kreal" ]; then :
      elif [ -z "$klive" ] && [ -n "$kbroken" ]; then broken="$kbroken"
      else s_=$(app_stats "$ag"); case "$s_" in */*) [ "${s_%/*}" = "${s_#*/}" ] || broken="$s_";; esac; fi
      if [ -n "$broken" ] && [ "${broken%/*}" != 0 ] && [ -n "$(app_datastore "$ag" "$ROWS")" ]; then
        # refused: its live instance would keep writing to the standby redis. Half-migrated by an earlier run (a bind or
        # unbind already recorded, process still on the old env)? Then say so -- "nothing changed" would be false (row 9/22)
        local half=""; while IFS=$'\t' read -r sgx _; do { [ -n "$(ledger_done "$sgx" "$ag" bind-valkey)" ] || [ -n "$(ledger_done "$sgx" "$ag" unbind-redis)" ]; } && half=1; done <<< "$svcs"
        local dnote; if [ -n "$half" ]; then dnote="app $broken RUNNING on a datastore service, HALF-MIGRATED by an earlier run (valkey bound/redis unbound, its live instance still on the old env writing to the standby redis) -- not continued; rollback --wave $WAVE --service <name>, or fix/cf stop it and apply again"
        else dnote="app $broken RUNNING before the wave on a datastore service -- not migrated, nothing changed; fix or cf stop it, then apply again"; fi
        say "!! $app: ${dnote#app }"
        while IFS=$'\t' read -r sg name; do [ -n "${SKIP[$sg]:-}" ] || ledger_add "$WAVE" "$sg" "$ag" drift fail 0 "$dnote"; done <<< "$svcs"; continue; fi
    fi
    say "== $app (${ag:0:8}) state=$st instances=$inst${broken:+ ($broken RUNNING before the wave: rebind only, no restart)}"
    local svc_ok=""; did=""
    # bind every wave service's valkey. A binding in progress (a bind of a killed run) is waited for, never adopted; the
    # record of a bind that FAILED is deleted first (CF refuses a second binding for the pair while it exists)
    while IFS=$'\t' read -r sg name; do
      [ -n "${SKIP[$sg]:-}" ] && { if [ "${SKIP[$sg]}" = survey-cap ]; then say "   $name: survey cap reached -- app left on redis for it"; else say "   $name: service skipped earlier -- app left on redis for it"; fi; continue; }
      vk="${VK[$sg]:-}"; [ -n "$vk" ] || { say "   $name: no valkey guid -- skipped"; continue; }
      if [ -n "$(ledger_done "$sg" "$ag" bind-valkey)" ]; then svc_ok="$svc_ok $sg"; continue; fi
      t0=$(date +%s); local br corpse=""; br=$(binding_ready "$ag" "$vk")
      case "$br" in
        ERR*) ledger_add "$WAVE" "$sg" "$ag" bind-valkey fail 0 "${br#ERR }"; say "   !! bind to valkey $name: ${br#ERR }"; fails=$((fails+1)); rollback_service "$sg" "$name" "$vk" "bind-valkey of $app: ${br#ERR }"; SKIP[$sg]=1; continue;;
        WAIT*)   # a slow bind of an earlier run: not the service's fault -- THIS APP is left as it is (redis binding kept, nothing restarted), the service and its other apps go on
          ledger_add "$WAVE" "$sg" "$ag" bind-valkey fail 0 "${br#WAIT } -- app left as it is"; say "   !! $app: ${br#WAIT } -- app left as it is, the wave goes on"; fails=$((fails+1))
          [ "$fails" -ge "$BREAKER" ] && { say "!! $fails failures in a row -- wave stopped (circuit breaker)"; survey_flush "the wave stops (circuit breaker)"; return 1; }; continue 2;;
        "ok "*) ledger_add "$WAVE" "$sg" "$ag" bind-valkey ok 0 "binding already present (${br#ok })"; svc_ok="$svc_ok $sg"; continue;;
        "corpse "*) corpse="${br#corpse }"
          if cfreq DELETE "/v3/service_credential_bindings/$corpse" && { [ -z "$R_JOB" ] || job_wait "$R_JOB" "$BIND_TIMEOUT"; }; then say "   failed binding ${corpse:0:8} (an earlier bind) deleted first"
          else ledger_add "$WAVE" "$sg" "$ag" bind-valkey fail $(( ($(date +%s)-t0)*1000 )) "failed binding $corpse (an earlier bind) could not be deleted: $R_ERR"; say "   !! bind to valkey $name: the failed binding ${corpse:0:8} could not be deleted: $R_ERR"; fails=$((fails+1)); rollback_service "$sg" "$name" "$vk" "bind-valkey of $app: failed binding $corpse not deletable: $R_ERR"; SKIP[$sg]=1; continue; fi;;
      esac
      if cfreq POST "/v3/service_credential_bindings" "{\"type\":\"app\",\"relationships\":{\"app\":{\"data\":{\"guid\":\"$ag\"}},\"service_instance\":{\"data\":{\"guid\":\"$vk\"}}}}" && { [ -z "$R_JOB" ] || job_wait "$R_JOB" "$BIND_TIMEOUT"; }; then
        ledger_add "$WAVE" "$sg" "$ag" bind-valkey ok $(( ($(date +%s)-t0)*1000 )) "${corpse:+failed binding $corpse deleted first}"; say "   bound -> valkey $name"; svc_ok="$svc_ok $sg"
      else ledger_add "$WAVE" "$sg" "$ag" bind-valkey fail $(( ($(date +%s)-t0)*1000 )) "$R_ERR"; say "   !! bind to valkey $name failed: $R_ERR"; fails=$((fails+1)); rollback_service "$sg" "$name" "$vk" "bind-valkey of $app failed: $R_ERR"; SKIP[$sg]=1; fi
    done <<< "$svcs"
    [ -n "$svc_ok" ] || { [ "$fails" -ge "$BREAKER" ] && { say "!! $fails failures in a row -- wave stopped (circuit breaker)"; survey_flush "the wave stops (circuit breaker)"; return 1; }; continue; }
    # unbind every standby
    local svc_ok2=""
    for sg in $svc_ok; do name=$(printf '%s\n' "$svcs" | awk -F'\t' -v s="$sg" '$1==s {print $2}'); vk="${VK[$sg]}"
      if [ -n "$(ledger_done "$sg" "$ag" unbind-redis)" ]; then svc_ok2="$svc_ok2 $sg"; continue; fi
      t0=$(date +%s); bg=$(binding_guid "$ag" "$sg")
      if [ "$bg" = ERR ]; then ledger_add "$WAVE" "$sg" "$ag" unbind-redis fail 0 "API error listing bindings"; fails=$((fails+1)); rollback_service "$sg" "$name" "$vk" "unbind-redis of $app: API error"; SKIP[$sg]=1; continue; fi
      if [ -z "$bg" ]; then ledger_add "$WAVE" "$sg" "$ag" unbind-redis ok 0 "no redis binding found (already gone)"; svc_ok2="$svc_ok2 $sg"; continue; fi
      if cfreq DELETE "/v3/service_credential_bindings/$bg" && { [ -z "$R_JOB" ] || job_wait "$R_JOB" "$BIND_TIMEOUT"; }; then
        ledger_add "$WAVE" "$sg" "$ag" unbind-redis ok $(( ($(date +%s)-t0)*1000 )) ""; say "   unbound <- standby $name"; svc_ok2="$svc_ok2 $sg"
      else ledger_add "$WAVE" "$sg" "$ag" unbind-redis fail $(( ($(date +%s)-t0)*1000 )) "$R_ERR"; say "   !! unbind from standby $name failed: $R_ERR"; fails=$((fails+1)); rollback_service "$sg" "$name" "$vk" "unbind-redis of $app failed: $R_ERR"; SKIP[$sg]=1; fi
    done
    [ -n "$svc_ok2" ] || { [ "$fails" -ge "$BREAKER" ] && { say "!! $fails failures in a row -- wave stopped (circuit breaker)"; survey_flush "the wave stops (circuit breaker)"; return 1; }; continue; }
    halt_check || { survey_flush "the wave halts"; return 1; }
    # ONE restart (recorded under every service of the app in this wave)
    local need=""; for sg in $svc_ok2; do [ -n "$(ledger_done "$sg" "$ag" restart)" ] || need=1; done   # any wave service of the app still without its restart (a neighbour rolled back since)
    if [ -n "$need" ]; then
      if [ "$st" = STOPPED ]; then for sg in $svc_ok2; do ledger_add "$WAVE" "$sg" "$ag" restart ok 0 "skipped: app STOPPED (rebind only)"; done; say "   restart skipped (app STOPPED)"
      elif [ -n "$broken" ]; then for sg in $svc_ok2; do ledger_add "$WAVE" "$sg" "$ag" restart ok 0 "skipped: app was $broken RUNNING before the wave (rebind only; the team restarts it)"; done; say "   restart skipped (app was $broken RUNNING before the wave -- the team restarts it; on the valkey from then)"
      else
        if restart_app "$ag" "$app" "$inst"; then for sg in $svc_ok2; do ledger_add "$WAVE" "$sg" "$ag" restart ok "$R_MS" "$R_NOTE"; done; say "   restarted ($R_NOTE)"
        else for sg in $svc_ok2; do ledger_add "$WAVE" "$sg" "$ag" restart fail 0 "$R_ERR"; done; say "   !! restart failed: $R_ERR"
          if [ -n "$SURVEY" ]; then   # --survey: kept as evidence, the service goes on (see survey_fail); a datastore service took today's path and counts
            if survey_fail "$ag" "$app" restart "$R_ERR"; then continue; fi
            fails=$((fails+1)); [ "$fails" -ge "$BREAKER" ] && { say "!! $fails failures in a row -- wave stopped (circuit breaker)"; survey_flush "the wave stops (circuit breaker)"; return 1; }; continue; fi
          fails=$((fails+1))
          for sg in $svc_ok2; do name=$(printf '%s\n' "$svcs" | awk -F'\t' -v s="$sg" '$1==s {print $2}'); rollback_service "$sg" "$name" "${VK[$sg]}" "restart of $app failed: $R_ERR"; SKIP[$sg]=1; done
          [ "$fails" -ge "$BREAKER" ] && { say "!! $fails failures in a row -- wave stopped (circuit breaker)"; survey_flush "the wave stops (circuit breaker)"; return 1; }; continue; fi
      fi
    fi
    # verify L1 (+ optional hook)
    need=""; for sg in $svc_ok2; do [ -n "$(ledger_done "$sg" "$ag" verify)" ] || need=1; done
    if [ -n "$need" ]; then
      t0=$(date +%s); local vfail=""
      if [ "$st" != STOPPED ] && [ -z "$broken" ]; then local s; s=$(app_stats "$ag"); [ "$s" != ERR ] && [ "${s%/*}" = "${s#*/}" ] && [ "${s%/*}" != 0 ] || vfail="instances $s"; fi
      for sg in $svc_ok2; do vk="${VK[$sg]}"
        bg=$(binding_guid "$ag" "$vk"); { [ "$bg" != ERR ] && [ -n "$bg" ]; } || vfail="${vfail:+$vfail; }no valkey binding ($(printf '%s' "$sg" | cut -c1-8))"
        bg=$(binding_guid "$ag" "$sg"); [ "$bg" = "" ] || vfail="${vfail:+$vfail; }redis binding still present/unknown ($(printf '%s' "$sg" | cut -c1-8))"
      done
      if [ -z "$vfail" ] && [ -s "$RUN/verify-hook.sh" ]; then bash "$RUN/verify-hook.sh" "$ag" "$app" >> "$RUN/verify-$WAVE.log" 2>&1 || vfail="verify-hook exit $?"; fi
      local vnote="L1 ok"; if [ -n "$broken" ]; then vnote="L1 ok (bindings only: app was $broken RUNNING before the wave)"; elif [ -n "$st" ]; then vnote="L1 ok (state $st)"; fi
      if [ -z "$vfail" ]; then for sg in $svc_ok2; do ledger_add "$WAVE" "$sg" "$ag" verify ok $(( ($(date +%s)-t0)*1000 )) "$vnote"; done; say "   verified${broken:+ (bindings only)}"; fails=0
      else for sg in $svc_ok2; do ledger_add "$WAVE" "$sg" "$ag" verify fail $(( ($(date +%s)-t0)*1000 )) "$vfail"; done; say "   !! verify FAILED: $vfail"
        if [ -n "$SURVEY" ]; then   # --survey: kept as evidence, the service goes on; a datastore service took today's path and counts
          if survey_fail "$ag" "$app" verify "$vfail"; then continue; fi
          fails=$((fails+1)); [ "$fails" -ge "$BREAKER" ] && { say "!! $fails failures in a row -- wave stopped (circuit breaker)"; survey_flush "the wave stops (circuit breaker)"; return 1; }; continue; fi
        fails=$((fails+1))
        for sg in $svc_ok2; do name=$(printf '%s\n' "$svcs" | awk -F'\t' -v s="$sg" '$1==s {print $2}'); rollback_service "$sg" "$name" "${VK[$sg]}" "verify of $app failed: $vfail"; SKIP[$sg]=1; done
        [ "$fails" -ge "$BREAKER" ] && { say "!! $fails failures in a row -- wave stopped (circuit breaker)"; survey_flush "the wave stops (circuit breaker)"; return 1; }; fi
    fi
  done < <(printf '%s\n' "$ROWS" | awk -F'\t' '!seen[$9]++ {print $9"\t"$8"\t"$12}')
  survey_flush   # --survey: the services whose last app was the loop's last app
  local nskip=0; for sg in "${!SKIP[@]}"; do nskip=$((nskip+1)); done
  ledger_add "$WAVE" "" "" wave-end ok 0 "$nskip service(s) skipped/rolled back; the rest on standby until confirm + grace"
  say "wave $WAVE done ($nskip service(s) need attention) -- status --wave $WAVE"
  return 0
}

cmd_apply(){
  local list; list=$(wave_list)
  [ -n "$list" ] || { echo "usage: migrate.sh apply --wave N | --waves A-B [--service X] [--yes] [--force] [--survey [--survey-max N]] [--run dir]"; exit 1; }
  wave0_guard "$list"
  [ -s "$PLAN" ] || { echo "no $PLAN"; exit 1; }
  [ -z "${MAXINFLIGHT:-}" ] || [[ "$MAXINFLIGHT" =~ ^[1-9][0-9]*$ ]] || { echo "!! --max-inflight: a whole number above 0 (the director's free workers), got '$MAXINFLIGHT' -- nothing done"; exit 1; }
  STOP_REQ=0; trap 'STOP_REQ=1; echo; echo "!! Ctrl-C: the running step completes and is recorded, then apply stops"' INT
  trap 'wave_unlock' EXIT
  ISSUE_STOP=""; local w; for w in $list; do WAVE="$w"; apply_wave || { echo "!! lane stopped at wave $w"; return 1; }; done   # a day-of create not accepted in time holds back every later create of this run
}

# ---- rollback / confirm / retire (DESIGN §3, §4) -------------------------------------------
# svc_select: ROWS = this wave's rows for --service (name or guid prefix); sets SG NAME VK
svc_select(){
  [ -n "$WAVE" ] && [ -n "${SVCF:-}" ] || { echo "usage: migrate.sh $SUB --wave N --service <name|guid> [--run dir] ..."; return 1; }
  ROWS=$(wave_rows "$WAVE" | awk -F'\t' -v f="$SVCF" '$3==f || index($4,f)==1'); [ -n "$ROWS" ] || { echo "wave $WAVE: no service matches --service $SVCF"; return 1; }
  SG=$(printf '%s\n' "$ROWS" | cut -f4 | sort -u); [ "$(printf '%s\n' "$SG" | wc -l | tr -d ' ')" = 1 ] || { echo "--service $SVCF matches several services in wave $WAVE"; return 1; }
  NAME=$(printf '%s\n' "$ROWS" | head -1 | cut -f3); VK=""; [ -z "$(ledger_done "$SG" "" create-valkey)" ] || VK=$(svc_note_guid "$SG")   # a voided create (lost / purged Valkey) has no Valkey to act on
  SVC_EV=$(ledger_lines | jq -r --arg s "$SG" 'select(.service==$s and .app=="" and .outcome=="ok" and (.step=="confirm" or .step=="retire")) | .step' | tail -1)
}
confirm_or_die(){ # confirm_or_die <prompt> <expected>
  [ -n "${YES:-}" ] && return 0
  have_tty || { echo "!! not a terminal and no --yes: refusing"; return 1; }
  local a; printf '%s' "$1"; a=$(ask); [ "$a" = "$2" ] || { echo "not confirmed"; return 1; }
}

cmd_rollback(){
  svc_select || return 1
  [ "$SVC_EV" = retire ] && { echo "!! $NAME: standby already RETIRED -- rollback impossible (DESIGN §3)"; return 1; }
  [ -n "$VK" ] || [ -n "$(ledger_done "$SG" "" rename-standby)" ] || { echo "$NAME: no valkey was created and the redis was not renamed -- nothing to roll back"; return 1; }
  if [ -n "${APPF:-}" ]; then ROWS=$(printf '%s\n' "$ROWS" | awk -F'\t' -v f="$APPF" '$8==f || index($9,f)==1'); [ -n "$ROWS" ] || { echo "no app matches --app $APPF"; return 1; }; fi
  local why="operator ${REASON:-no reason given}"; [ -n "${APPF:-}" ] && why="$why (app-level override --app $APPF)"
  local n; n=$(printf '%s\n' "$ROWS" | cut -f9 | sort -u | wc -l | tr -d ' ')
  if [ -n "${APPF:-}" ]; then echo "ROLLBACK wave $WAVE service $NAME ($(printf '%s' "$SG" | cut -c1-8)), --app $APPF only: $n app(s) back on ${NAME}-redis-standby; names stay (the other apps keep the valkey as $NAME)"
  else echo "ROLLBACK wave $WAVE service $NAME ($(printf '%s' "$SG" | cut -c1-8)): names back (redis -> $NAME, valkey ${VK:+$(printf '%s' "$VK" | cut -c1-8) }-> $(staged_name "$NAME"), kept), then $n app(s) back on the redis"; fi
  [ "$SVC_EV" = confirm ] && echo "   note: service was CONFIRMED -- writes made to the valkey since cutover are lost for it"
  confirm_or_die "type yes to roll back: " yes || return 1
  # Ctrl-C is IGNORED for the whole rollback (children inherit the ignore: a handler would keep this shell alive but still
  # kill the jq/awk between a CF call and its ledger line). A half rollback is worse than a slow one; kill -TERM if you must.
  trap '' INT; echo "(Ctrl-C is ignored until this service's rollback has run to its end)"
  wave_lock "$WAVE" || return 1; trap 'wave_unlock' EXIT
  NAMES_FAILED=""; rollback_service "$SG" "$NAME" "$VK" "$why"
  write_inventory; wave_unlock   # the inventory is a derived view: names back / a voided create must show in it now, not at the next apply
  [ -z "$NAMES_FAILED" ] || { echo "!! names not restored ($R_NAMES) -- fix, then rollback --wave $WAVE --service $NAME again; status --wave $WAVE"; return 1; }
  [ "$(app_last_any_fail "$SG")" = 0 ] || { echo "!! some apps did not roll back -- status --wave $WAVE"; return 1; }
  if [ "$WAVE" = 0 ]; then echo "rolled back -- status --wave 0; it is open again in the previous phase's record: it comes back into a plan at the next re-scan + plan --done $RUN into a new --run"
  else echo "rolled back -- status --wave $WAVE; re-migrate later with: apply --wave $WAVE --service $NAME"; fi
}
app_last_any_fail(){ # 1 if any app of the service has a last event rollback:fail
  ledger_lines | jq -rs --arg s "$1" '[.[] | select(.service==$s and .app!="")] | group_by(.app) | map(last) | map(select(.step=="rollback" and .outcome=="fail")) | length > 0' | grep -q true && echo 1 || echo 0; }

cmd_confirm(){
  svc_select || return 1
  [ -n "${BY:-}" ] || { echo "usage: migrate.sh confirm --wave N --service <name> --by <team> [--grace ${GRACE}]"; return 1; }
  case "$SVC_EV" in retire) echo "$NAME: already retired"; return 1;; confirm) echo "$NAME: already confirmed ($(ledger_lines | jq -r --arg s "$SG" 'select(.service==$s and .step=="confirm" and .outcome=="ok") | .ts+" "+.note' | tail -1))"; return 0;; esac
  printf '%s' "$GRACE" | grep -qE '^[0-9]+h$' || { echo "--grace must be <hours>h (e.g. 336h = 14 days)"; return 1; }
  local notv="" ag app aflags last
  while IFS=$'\t' read -r ag app aflags; do
    case ",$aflags," in *,no-binding:*) continue;; esac
    last=$(app_last "$SG" "$ag"); [ "$last" = verify ] || notv="$notv $app(${last:-pending})"
  done < <(printf '%s\n' "$ROWS" | awk -F'\t' -v s="$SG" '$4==s && !seen[$9]++ {print $9"\t"$8"\t"$12}')
  [ -z "$notv" ] || { echo "!! $NAME: not every app is VERIFIED --$notv -- confirm means the team signed off on a fully migrated service"; return 1; }
  ledger_add "$WAVE" "$SG" "" confirm ok 0 "by $BY; grace $GRACE; recorded by $OP"
  echo "$NAME: CONFIRMED by $BY -- standby ${NAME}-redis-standby kept for $GRACE, then 'retire --wave $WAVE --service $NAME'"
}

DELETE_TIMEOUT="${DELETE_TIMEOUT:-1500}"
cmd_retire(){
  svc_select || return 1
  case "$SVC_EV" in retire) echo "$NAME: already retired"; return 0;; confirm) ;; *) echo "!! $NAME: not confirmed -- 'confirm --wave $WAVE --service $NAME --by <team>' first"; return 1;; esac
  local cts grace until nowts; cts=$(ledger_lines | jq -r --arg s "$SG" 'select(.service==$s and .step=="confirm" and .outcome=="ok") | .ts' | tail -1)
  grace=$(ledger_lines | jq -r --arg s "$SG" 'select(.service==$s and .step=="confirm" and .outcome=="ok") | .note' | tail -1 | grep -oE 'grace [0-9]+h' | grep -oE '[0-9]+')
  until=$(( $(date -u -d "$cts" +%s 2>/dev/null || date -u -j -f %Y-%m-%dT%H:%M:%SZ "$cts" +%s) + ${grace:-24}*3600 )); nowts=$(date +%s)
  local forced=""
  if [ "$nowts" -lt "$until" ]; then
    if [ -n "${FORCE:-}" ]; then forced="grace overridden (--force)"; echo "!! standby grace runs until $(date -u -r "$until" +%FT%TZ 2>/dev/null || date -u -d "@$until" +%FT%TZ) -- overriding with --force (recorded)"
    else echo "!! $NAME: standby grace runs until $(date -u -r "$until" +%FT%TZ 2>/dev/null || date -u -d "@$until" +%FT%TZ) -- refusing (--force to override, recorded)"; return 1; fi
  fi
  # live checks on the standby: it exists under the expected name, nothing is bound to it
  local j; j=$(cfx "/v3/service_instances/$SG" 2>/dev/null); cf_json_ok "$j" || { echo "!! cannot read standby $SG: $(printf '%s' "$j" | jq -r '.errors[0].detail // "no/invalid response"' 2>/dev/null)"; return 1; }
  local sname; sname=$(printf '%s' "$j" | jq -r .name)
  [ "$sname" = "${NAME}-redis-standby" ] || { echo "!! standby $SG is named '$sname', expected '${NAME}-redis-standby' -- refusing (drift)"; return 1; }
  local bl; bl=$(cflist "/v3/service_credential_bindings?service_instance_guids=$SG") || { echo "!! cannot list bindings of the standby (API error) -- refusing"; return 1; }
  local nb; nb=$(printf '%s' "$bl" | jq '.resources|length')
  [ "$nb" = 0 ] || { echo "!! $nb binding(s)/key(s) still on the standby:"; printf '%s' "$bl" | jq -r '.resources[] | "   \(.type) \(.name // "") app=\(.relationships.app.data.guid // "-")"'; echo "   refusing -- these consumers were never migrated"; return 1; }
  # connection census on the standby: hook, or the operator attests it was done by hand
  local census
  if [ -s "$RUN/retire-census.sh" ]; then
    if bash "$RUN/retire-census.sh" "$SG" "$NAME" >> "$RUN/retire-census-$WAVE.log" 2>&1; then census="census hook ok"
    else echo "!! retire-census.sh says someone is still connected to ${NAME}-redis-standby (exit $?, see retire-census-$WAVE.log) -- refusing"; return 1; fi
  elif [ -n "${NO_CENSUS:-}" ]; then census="census attested by hand ($OP, --no-census)"
  else echo "!! no $RUN/retire-census.sh hook: run the connection census on ${NAME}-redis-standby yourself (CLIENT LIST / discovery 'run') and pass --no-census to attest it is empty"; return 1; fi
  echo "RETIRE wave $WAVE: DELETE ${NAME}-redis-standby ($SG) -- the Redis and its data are destroyed; rollback becomes IMPOSSIBLE"
  echo "   confirmed $cts by: $(ledger_lines | jq -r --arg s "$SG" 'select(.service==$s and .step=="confirm" and .outcome=="ok") | .note' | tail -1)"
  confirm_or_die "type the service name ($NAME) to continue: " "$NAME" || return 1
  confirm_or_die "type delete to destroy ${NAME}-redis-standby: " delete || return 1
  wave_lock "$WAVE" || return 1; trap 'wave_unlock' EXIT
  local t0; t0=$(date +%s)
  if cfreq DELETE "/v3/service_instances/$SG" && { [ -z "$R_JOB" ] || job_wait "$R_JOB" "$DELETE_TIMEOUT"; }; then
    ledger_add "$WAVE" "$SG" "" retire ok $(( ($(date +%s)-t0)*1000 )) "deleted ${NAME}-redis-standby; $census${forced:+; $forced}${YES:+; --yes}"
    say "$NAME: standby deleted ($(( $(date +%s)-t0 ))s) -- the IP is released when BOSH finishes the delete-deployment"
  else
    ledger_add "$WAVE" "$SG" "" retire fail $(( ($(date +%s)-t0)*1000 )) "DELETE failed: $R_ERR"
    say "!! $NAME: delete FAILED: $R_ERR -- the standby still exists"; wave_unlock; return 1
  fi
  wave_unlock
}

case "$SUB" in
  plan)      cmd_plan "$ARG" ;;
  provision) cmd_provision ;;
  apply)     cmd_apply ;;
  dry-run)   cmd_dryrun ;;
  preflight) cmd_preflight ;;
  status) if [ -n "$WAVE" ]; then cmd_status; else cmd_summary; write_inventory; fi ;;
  provision-check) cmd_provcheck ;;
  provision-status) cmd_provstatus ;;
  name-sync) cmd_namesync ;;
  name-check) cmd_namecheck ;;
  rollback)  cmd_rollback ;;
  confirm)   cmd_confirm ;;
  retire)    cmd_retire ;;
  *) echo "usage: migrate.sh plan <report.csv> [--services ERE] [--spaces FILE] [--done OLD-RUN] | name-check [--fix] [--wave N|--waves A-B] | provision --wave N|--waves A-B [--yes] | provision-status [--wave N] | provision-check [--waves A-B] [--no-bosh] | preflight --wave N [--free-ips N] | dry-run --wave N | apply --wave N|--waves A-B [--yes] [--survey [--survey-max N]] | status [--wave N] | name-sync --wave N|--waves A-B"
     echo "       rollback --wave N --service Y [--app X] [--reason ..] | confirm --wave N --service Y --by <team> [--grace 336h] | retire --wave N --service Y [--no-census] [--force]   (all: --run <dir>)"; exit 1 ;;
esac
