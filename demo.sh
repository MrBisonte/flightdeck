#!/usr/bin/env bash
# The whole pipeline, end to end, on the committed fixtures.
#
#   ./demo.sh              every step, timed, on the fixtures alone
#   ./demo.sh build        raw, typed, curated, gold, publish. No load, no exporter
#   ./demo.sh <step>       one step: check raw typed curated gold publish load export
#   ./demo.sh --live DIR   read every session file in DIR, and nothing else
#
# build and the single steps read the fixtures plus the recording store, when
# warehouse/store has one. FLIGHT_STORE_DIR names another folder, and an empty
# value turns the store off. To fill it:
#   python scripts/recordings.py pull warehouse/store
# The full run leaves the store out, because its tests check the fixtures' numbers.
#
# Live play falls back to fixtures by simply omitting --live. That is the whole
# kill switch: there is no live-only state to unwind.
set -euo pipefail

cd "$(dirname "$0")"

DB=warehouse/flightdeck.duckdb
SOURCE_GLOB='fixtures/raw/*.jsonl'
SOURCE_LABEL='committed fixtures'
STORE_DIR="${FLIGHT_STORE_DIR-warehouse/store}"

# Only emit terminal codes to a real terminal. Piped or recorded output would
# otherwise carry raw escape sequences into the transcript.
if [ -t 1 ]; then
  bold=$(tput bold 2>/dev/null || true)
  dim=$(tput dim 2>/dev/null || true)
  off=$(tput sgr0 2>/dev/null || true)
else
  bold=''; dim=''; off=''
fi

step_start=0
banner () {
  step_start=$SECONDS
  printf '\n%s== %s ==%s\n' "$bold" "$1" "$off"
}
done_in () {
  printf '%s   (%ss)%s\n' "$dim" "$((SECONDS - step_start))" "$off"
}

require () {
  command -v "$1" >/dev/null 2>&1 || {
    echo "FAIL: $1 is not on PATH." >&2
    echo "Hint: $2" >&2
    exit 1
  }
}

# ---------------------------------------------------------------- arguments
if [ "${1:-}" = "--live" ]; then
  live_dir="${2:?--live needs a directory}"
  ls "$live_dir"/*.jsonl >/dev/null 2>&1 || {
    echo "FAIL: no *.jsonl under $live_dir" >&2; exit 1; }
  # Sanitize a live capture before the pipeline reads it. Without this the raw
  # user agent reaches the curated layer and the exporter payload, and a live
  # demo puts the browser build on screen.
  #
  # --live, not the fixture scrub. A capture keeps an origin that
  # fixtures/reference/origins.csv lists, so the session can report where it
  # came from. Every other origin is masked down to its class.
  #
  # The folder is emptied first. The pipeline reads every file in it, and a file
  # of the last live run is not part of this one.
  rm -rf warehouse/live
  mkdir -p warehouse/live
  python scripts/sanitize_flightlog.py --live "$live_dir" warehouse/live >/dev/null
  SOURCE_GLOB='warehouse/live/*.jsonl'
  SOURCE_LABEL="live capture, $(ls warehouse/live | wc -l | tr -d ' ') files"
  STORE_DIR=''
  shift 2
fi
what="${1:-all}"
[ "$what" = all ] && STORE_DIR=''

# A variable that DuckDB never gets reads as NULL there, and the raw layer then
# reads no store.
store_settings=''
if [ -n "$STORE_DIR" ]; then
  # DuckDB is a native Windows binary. It cannot read a Git Bash path such as
  # /c/Users/..., so convert to C:/Users/... where cygpath exists. On Linux and
  # macOS there is no cygpath and the path passes through unchanged.
  if command -v cygpath >/dev/null 2>&1; then STORE_DIR=$(cygpath -m "$STORE_DIR"); fi
  if ls "$STORE_DIR"/recordings-*.parquet >/dev/null 2>&1; then
    store_settings="SET variable store_recordings = '$STORE_DIR/recordings-*.parquet';"
    SOURCE_LABEL="$SOURCE_LABEL, plus the recording store in $STORE_DIR"
  fi
  if [ -f "$STORE_DIR/last_fetch.parquet" ]; then
    store_settings="$store_settings SET variable store_last_fetch = '$STORE_DIR/last_fetch.parquet';"
  fi
fi

require duckdb "https://duckdb.org/docs/installation/"
require python "install Python 3.9 or newer"

mkdir -p warehouse/curated

# The one gate list. CI runs this step rather than its own copy of it.
run_check () {
  banner "Checks: credentials, sanitization, docs, tests"
  bash scripts/scan_secrets.sh
  python scripts/sanitize_flightlog.py --check fixtures/raw
  python scripts/check_ste.py README.md ROADMAP.md docs/*.md docs/adr/*.md docs/qa/*.md \
    fixtures/SANITIZATION.md fixtures/reference/README.md web/README.md
  # -rs prints the reason of each skip. In a workflow a skip fails: tests/ci_skips.py.
  python -m pytest tests/ -q -rs || {
    echo "Hint: test_gold.py compares the last build with the fixtures. After a build" >&2
    echo "with a store or with --live, run FLIGHT_STORE_DIR= ./demo.sh build first." >&2
    exit 1
  }
  done_in
}

run_raw () {
  banner "Raw, JSONL to Hive partitioned Parquet, keyed on the server clock"
  echo "  source: $SOURCE_LABEL"
  rm -rf warehouse/raw
  duckdb "$DB" -c "SET variable raw_glob = '$SOURCE_GLOB'; $store_settings" -f pipeline/00_raw.sql
  find warehouse/raw -name '*.parquet' | sed 's/^/  /'
  duckdb "$DB" -c "SELECT count(*) AS records_landed FROM read_parquet('warehouse/raw/**/*.parquet');"
  done_in
}

run_typed () {
  banner "Typed, the documented model, with the contract enforced"
  duckdb "$DB" -f pipeline/10_typed.sql
  duckdb "$DB" -c "SELECT * FROM contract_reconciliation;"
  duckdb "$DB" -c "SELECT relation, reason, count(*) AS n FROM quarantine GROUP BY ALL ORDER BY n DESC;"
  done_in
}

run_curated () {
  banner "Curated, the questions worth asking"
  duckdb "$DB" -f pipeline/20_curated.sql
  echo "  -- four clocks: does the page agree with the server --"
  duckdb "$DB" -c "SELECT * FROM clock_skew;"
  echo "  -- and where did it go quiet --"
  duckdb "$DB" -c "SELECT * FROM gap_explained;"
  echo "  -- frame time per section --"
  duckdb "$DB" -c "SELECT * FROM frame_time_by_span;"
  echo "  -- nothing lost, and proven, not assumed --"
  duckdb "$DB" -c "SELECT * FROM loss_accounting;"
  echo "  -- documented domain versus what was actually played --"
  duckdb "$DB" -c "SELECT dimension, documented, exercised, never_seen FROM dimension_coverage;"
  done_in
}

run_gold () {
  banner "Gold, the game domain at the run grain"
  local part
  for part in pipeline/2[1-4]_gold_*.sql; do duckdb "$DB" -f "$part"; done
  echo "  -- what happened in the game --"
  duckdb "$DB" -c "SELECT runs, characters_played, avg_run_sim_s, max_kills FROM game_summary;"
  echo "  -- and how the boss fights ended --"
  duckdb "$DB" -c "SELECT boss_key, encounters, defeated, died, unresolved FROM boss_encounters_by_kind;"
  done_in
}

run_publish () {
  banner "Publish, curated relations as open Parquet"
  duckdb "$DB" -f pipeline/25_publish.sql
  ls -1 warehouse/curated/*.parquet | sed 's/^/  /'
  done_in
}

run_load () {
  banner "Load, curated Parquet into PostgreSQL"
  python pipeline/30_load_postgres.py
  done_in
}

run_export () {
  banner "Export, the same files in two wire formats. Dry run"
  python pipeline/40_export.py
  done_in
}

total_start=$SECONDS
case "$what" in
  check)   run_check ;;
  raw)     run_raw ;;
  typed)   run_typed ;;
  curated) run_curated ;;
  gold)    run_gold ;;
  publish) run_publish ;;
  load)    run_load ;;
  export)  run_export ;;
  build)   run_raw; run_typed; run_curated; run_gold; run_publish ;;
  # check after publish: the gold and export tests read the published Parquet.
  all)     run_raw; run_typed; run_curated; run_gold; run_publish; run_check; run_load; run_export ;;
  *)       echo "unknown step: $what" >&2; sed -n '2,9p' "$0" >&2; exit 2 ;;
esac

printf '\n%stotal %ss%s\n' "$bold" "$((SECONDS - total_start))" "$off"
