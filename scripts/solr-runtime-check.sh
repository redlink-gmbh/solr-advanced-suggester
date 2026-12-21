#!/usr/bin/env bash
#
# Runtime smoke test: loads the already-built plugin jar into a *real* Solr server
# (docker image solr:<version>) and queries the /suggester handler.
#
# Usage: solr-runtime-check.sh <solr-version> <path/to/solr-advanced-suggester.jar>
#
# Writes a JUnit XML report to $REPORT_FILE
# (default: target/runtime-check/TEST-solr-runtime-<solr-version>.xml).
#
# Needs: docker, curl, jq. Run from the repository root.
set -euo pipefail

SOLR_VERSION="${1:?usage: $0 <solr-version> <jar>}"
JAR="${2:?usage: $0 <solr-version> <jar>}"
[[ -f "$JAR" ]] || { echo "jar not found: $JAR" >&2; exit 2; }

REPORT_FILE="${REPORT_FILE:-target/runtime-check/TEST-solr-runtime-${SOLR_VERSION}.xml}"
SUITE="Runtime Check (Solr ${SOLR_VERSION})"
CLASS="io.redlink.solr.suggestion.RuntimeCheck.Solr${SOLR_VERSION//./_}"

WORK="$(mktemp -d)"
NAME="solr-runtime-check-$$"
PORT="${SOLR_PORT:-8983}"
BASE="http://localhost:${PORT}/solr"
FIELD=dynamic_multi_stored_suggest_analyzed_name

CASES=()
FAILURES=0
SUITE_START=$SECONDS

esc() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'; }

write_report() {
  mkdir -p "$(dirname "$REPORT_FILE")"
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo "<testsuite name=\"$(esc "$SUITE")\" tests=\"${#CASES[@]}\" failures=\"$FAILURES\" errors=\"0\" skipped=\"0\" time=\"$((SECONDS - SUITE_START))\">"
    for c in ${CASES[@]+"${CASES[@]}"}; do echo "  $c"; done
    echo '</testsuite>'
  } > "$REPORT_FILE"
  echo "JUnit report: $REPORT_FILE"
}

cleanup() {
  status=$?
  if [[ $status -ne 0 ]]; then
    echo "::group::Solr container log"
    docker logs "$NAME" 2>&1 | tail -n 200 || true
    echo "::endgroup::"
  fi
  write_report || true
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  # files created by the container belong to uid 8983: take them back before deleting
  docker run --rm --user 0 --entrypoint chown -v "$WORK:/w" "solr:${SOLR_VERSION}" \
    -R "$(id -u):$(id -g)" /w >/dev/null 2>&1 || true
  rm -rf "$WORK" 2>/dev/null || true
  exit $status
}
trap cleanup EXIT

# check <name> <command...>   -- records a testcase; the command's output becomes the failure message
check() {
  local name="$1"; shift
  local start=$SECONDS rc=0 out
  out="$("$@" 2>&1)" || rc=$?
  local time=$((SECONDS - start))
  if [[ $rc -eq 0 ]]; then
    echo "PASS: $name"
    CASES+=("<testcase classname=\"$CLASS\" name=\"$(esc "$name")\" time=\"$time\"/>")
  else
    echo "FAIL: $name${out:+ - $out}"
    CASES+=("<testcase classname=\"$CLASS\" name=\"$(esc "$name")\" time=\"$time\"><failure message=\"$(esc "${out:-failed}")\"/></testcase>")
    FAILURES=$((FAILURES + 1))
    return 1
  fi
}

# --- test steps -------------------------------------------------------------

start_solr() {
  # Solr home: <home>/lib/*.jar (shared lib) + <home>/core/{core.properties,conf/}
  mkdir -p "$WORK/home/lib" "$WORK/home/core/conf"
  cp "$JAR" "$WORK/home/lib/"
  cp -r src/test/resources/solr-home/config/. "$WORK/home/core/conf/"
  echo "name=core" > "$WORK/home/core/core.properties"
  chmod -R a+rwX "$WORK/home"   # the container runs as uid 8983

  docker run -d --name "$NAME" -p "${PORT}:8983" \
    -e SOLR_OPTS="-DruntimeLib=false" \
    -v "$WORK/home:/var/solr/data" \
    "solr:${SOLR_VERSION}" solr-foreground --user-managed >/dev/null

  for _ in $(seq 1 60); do
    curl -sf "${BASE}/core/admin/ping?wt=json" >/dev/null 2>&1 && return 0
    sleep 2
  done
  echo "core did not come up within 120s"
  return 1
}

index_documents() {
  curl -sf -X POST "${BASE}/core/update?commit=true" -H 'Content-Type: application/json' -d '[
    {"_id_":"1","_type_":"Asset","'"$FIELD"'":"Sebastien Loeb"},
    {"_id_":"2","_type_":"Asset","'"$FIELD"'":"Sebastien Loeb"},
    {"_id_":"3","_type_":"Asset","'"$FIELD"'":"Sebastian Vettel"}
  ]' >/dev/null
}

query_suggester() {
  curl -sf -G "${BASE}/core/suggester" \
    --data-urlencode "wt=json" --data-urlencode "json.nl=map" \
    --data-urlencode "suggestion=true" \
    --data-urlencode "q=sebasti" \
    --data-urlencode "suggestion.field=${FIELD}" \
    --data-urlencode "suggestion.df=${FIELD}" > "$WORK/resp.json"
  jq -c '.suggestions' "$WORK/resp.json"
}

expect() { # expect <jq-filter> <expected> <description>
  local actual
  actual="$(jq -r --arg f "$FIELD" "$1" "$WORK/resp.json")"
  [[ "$actual" == "$2" ]] || { echo "$3: expected '$2' but got '$actual'"; return 1; }
}

log_is_clean() {
  local hits
  hits="$(docker logs "$NAME" 2>&1 | grep -E "SolrCore failed to load|NoClassDefFoundError|NoSuchMethodError|ClassNotFoundException" || true)"
  [[ -z "$hits" ]] || { echo "$hits" | head -n 10; return 1; }
}

# --- run --------------------------------------------------------------------

echo "Testing $(basename "$JAR") on solr:${SOLR_VERSION}"

# Without a running Solr there is nothing else to test.
check "start Solr and load core with plugin" start_solr || exit 1
check "index documents" index_documents || exit 1
check "request /suggester" query_suggester || exit 1

check "suggestion_count is 2" expect '.suggestions.suggestion_count' 2 "suggestion_count" || true
check "'Sebastien Loeb' count is 2" expect '.suggestions.suggestion_facets[$f]["Sebastien Loeb"]' 2 "Sebastien Loeb" || true
check "'Sebastian Vettel' count is 1" expect '.suggestions.suggestion_facets[$f]["Sebastian Vettel"]' 1 "Sebastian Vettel" || true
check "no errors in Solr log" log_is_clean || true

if [[ $FAILURES -gt 0 ]]; then
  echo "$FAILURES check(s) failed on Solr ${SOLR_VERSION}" >&2
  exit 1
fi
echo "OK: plugin works on Solr ${SOLR_VERSION}"
