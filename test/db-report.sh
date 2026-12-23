#!/usr/bin/env bash
# dork-db's reporting paths with a LONG differ result. Offline: `supabase` is
# a stub whose `db diff` reports thousands of missing objects, and no
# database is involved. Guards the regression where shortening a long list
# with `head` killed the run (SIGPIPE + pipefail + set -e = exit 141) before
# it printed what to do. Needs git and jq. Run: ./test/db-report.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DORK_DB="$HERE/../bin/dork-db"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0

command -v jq >/dev/null 2>&1 || { echo "skip: jq not installed"; exit 0; }

mkdir -p "$WORK/bin" "$WORK/repo/supabase/migrations"
cat > "$WORK/bin/supabase" <<'STUB'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "db diff")
    echo "Creating shadow database..."
    awk 'BEGIN {
      printf "{\"diff\":\"";
      for (i = 1; i <= 4000; i++) printf "drop policy \\\"policy_number_%d_with_a_long_name\\\" on \\\"public\\\".\\\"some_table\\\";\\n", i;
      printf "\",\"dropStatements\":[";
      for (i = 1; i <= 4000; i++) printf "%s\"drop policy \\\"policy_number_%d_with_a_long_name\\\" on \\\"public\\\".\\\"some_table\\\";\"", (i > 1 ? "," : ""), i;
      print "]}" }' ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$WORK/bin/supabase"
export PATH="$WORK/bin:$PATH"

cd "$WORK/repo"
git init -q
printf 'project_id = "dorkreport"\n' > supabase/config.toml
echo 'select 1;' > supabase/migrations/20260101000000_a.sql

rc=0
out="$("${BASH:-bash}" "$DORK_DB" repair --verify-local 2>&1)" || rc=$?
if [[ "$rc" -eq 1 ]]; then PASS=$((PASS + 1)); echo "ok   verify-local exits 1 on missing objects (not 141)"; else FAIL=$((FAIL + 1)); echo "FAIL verify-local exit code: $rc (want 1)"; fi
if grep -q "MISSING 4000 object(s)" <<<"$out" && grep -q "Fix it with:" <<<"$out"; then
  PASS=$((PASS + 1)); echo "ok   …and still says how to fix it after a long list"
else
  FAIL=$((FAIL + 1)); echo "FAIL the advice after the list is missing"; printf '%s\n' "$out" | tail -5 | sed 's/^/  /'
fi
if [[ "$(grep -c 'drop policy' <<<"$out")" -eq 30 ]]; then PASS=$((PASS + 1)); echo "ok   …and the list is cut to 30 lines"; else FAIL=$((FAIL + 1)); echo "FAIL list length: $(grep -c 'drop policy' <<<"$out")"; fi
if [[ -z "$(ls -d "${TMPDIR:-/tmp}"/dork-db.* 2>/dev/null)" ]]; then PASS=$((PASS + 1)); echo "ok   no scratch directory left behind"; else echo "note: a dork-db.* scratch dir exists in \$TMPDIR (another run in progress?)"; fi

echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
