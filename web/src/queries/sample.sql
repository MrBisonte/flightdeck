-- The page /sample. It uses every shared part once. A list has a LIMIT, because the
-- page would grow with each recording and pass the size limit of the tests.

-- name: records
SELECT landed_records, clean_records, quarantined_records
FROM contract_reconciliation

-- name: shots
-- max, because it gives a row when nobody played the wizard.
SELECT coalesce(max(shots), 0) AS shots
FROM character_combat
WHERE character_key = 'wizard'

-- name: runs
SELECT row_number() OVER (ORDER BY started_srv) AS run,
       character_key AS hero,
       crow_kills,
       skeleton_kills,
       kill_events AS kills,
       duration_s,
       CASE outcome
         WHEN 'unresolved, page load ended first' THEN 'page closed'
         ELSE outcome
       END AS ending
FROM fact_run
ORDER BY run
LIMIT 20

-- name: counter
SELECT count(*) AS runs,
       count(*) FILTER (WHERE agrees) AS agreeing_runs
FROM kill_reconciliation

-- name: reconciliation
SELECT character_key AS hero, counter_kills, event_kills, agrees
FROM kill_reconciliation
ORDER BY event_kills DESC, run_id
LIMIT 20
