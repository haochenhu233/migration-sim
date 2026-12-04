#!/usr/bin/env bash
# make-bundle.sh -- assemble the client-facing MIGRATION bundle: the tool, its two helpers and the three
# operator documents, nothing else (no sim apps, no tests, no SBX scripts, no git). Re-run after every
# change to migrate/; the client never pulls this repository.
#     bash scripts/make-bundle.sh [--out <dir>]    # default: ./bundles under the CURRENT directory  ->  <dir>/redis-migrate/  +  <dir>/redis-migrate.tgz
# Layout of the bundle (flat, so the documents say `bash migrate.sh ...` from its root):
#     migrate.sh  free-ips.sh  example/safe-run.sh  TRAINING.md  RUNBOOK.md  ROLLBACK-CAUSES.md  VERSION
# Refuses a dirty worktree (the VERSION would lie) unless FORCE=1.
set -euo pipefail
sha(){ if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1"; else sha256sum "$1"; fi | cut -c1-16; }
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$HERE/.."; OUT="$PWD/bundles"
while [ $# -gt 0 ]; do case "$1" in --out) OUT="$2"; shift 2;; *) echo "usage: make-bundle.sh [--out <dir>]" >&2; exit 2;; esac; done
NAME=redis-migrate
FILES=(migrate/migrate.sh migrate/free-ips.sh migrate/example/safe-run.sh migrate/TRAINING.md migrate/RUNBOOK.md migrate/ROLLBACK-CAUSES.md)
cd "$ROOT"
if [ -n "$(git status --porcelain -- "${FILES[@]}")" ] && [ -z "${FORCE:-}" ]; then
  echo "!! uncommitted changes in bundle files -- commit first (or FORCE=1):"; git status --short -- "${FILES[@]}"; exit 1; fi
for f in "${FILES[@]}"; do [ -s "$f" ] || { echo "!! missing: $f"; exit 1; }; grep -qU $'\r' "$f" && { echo "!! CRLF line endings in $f"; exit 1; }; done
bash -n migrate/migrate.sh migrate/free-ips.sh migrate/example/safe-run.sh
# the documents must not point back at this repository or at our own paths
if grep -nE '~/ocfp|migration-sim|redis-consumer-discovery/|git pull|knowledge/|DEMO-SBX|DESIGN\.md|migrate/migrate\.sh' migrate/TRAINING.md migrate/RUNBOOK.md migrate/ROLLBACK-CAUSES.md; then
  echo "!! the documents above reference the repository, not the bundle -- fix before bundling"; exit 1; fi
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"; D="$OUT/$NAME"; rm -rf "$D"; mkdir -p "$D/example"
cp migrate/migrate.sh migrate/free-ips.sh migrate/TRAINING.md migrate/RUNBOOK.md migrate/ROLLBACK-CAUSES.md "$D/"; cp migrate/example/safe-run.sh "$D/example/"
find "$D" -type f -exec chmod 644 {} +; chmod 755 "$D"/*.sh "$D"/example/*.sh
commit=$(git rev-parse --short HEAD); when=$(git log -1 --format=%cd --date=short)
{ echo "bundle: $NAME"; echo "built: $(date -u +%Y-%m-%dT%H:%MZ) from migration-sim commit $commit ($when)"
  echo "start here: TRAINING.md (the path, step by step), then RUNBOOK.md (every option)"; echo; echo "files (sha256):"
  (cd "$D" && for f in migrate.sh free-ips.sh example/safe-run.sh TRAINING.md RUNBOOK.md ROLLBACK-CAUSES.md; do printf '  %s  %s\n' "$(sha "$f")" "$f"; done); } > "$D/VERSION"
tar -C "$OUT" -czf "$OUT/$NAME.tgz" "$NAME"
echo "wrote $D/ and $OUT/$NAME.tgz ($(du -h "$OUT/$NAME.tgz" | cut -f1)) -- commit $commit"; cat "$D/VERSION"
