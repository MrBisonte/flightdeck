-- The page /explore. An example says what a reader asks, so each one stands alone and has
-- a stated order and a LIMIT. The editor opens with the query `first`.
-- A new table needs a line in `row_counts`. test/explore.test.ts fails without it.

-- name: first
-- The best run of each hero.
SELECT
    character_key AS hero,
    kill_events AS kills,
    duration_s AS seconds,
    last_map
FROM fact_run
QUALIFY row_number() OVER (
    PARTITION BY character_key
    ORDER BY kill_events DESC,
        started_srv
) = 1
ORDER BY kills DESC, hero

-- name: kill_check
-- The counter on the screen counts crows only.
WITH logged AS (
    SELECT run_id, count(*) AS crows
    FROM run_kill_events
    WHERE victim = 'crow'
    GROUP BY run_id
)
SELECT
    r.character_key AS hero,
    r.kills AS on_screen,
    coalesce(l.crows, 0) AS in_event_log,
    in_event_log = on_screen AS agrees
FROM fact_run r
LEFT JOIN logged l USING (run_id)
-- A run that disagrees comes first.
ORDER BY agrees, r.started_srv DESC
LIMIT 10

-- name: growth
-- A beat is the record the game sends each second.
WITH days AS (
    SELECT
        CAST(epoch_ms(hello_srv) AS DATE) AS date,
        count(*) AS page_loads,
        sum(beats) AS beats
    FROM sessions
    GROUP BY date
)
SELECT
    strftime(date, '%Y-%m-%d') AS day,
    page_loads,
    beats,
    sum(beats) OVER (ORDER BY date) AS so_far
FROM days
ORDER BY date DESC
LIMIT 10

-- name: streaks
-- At most one second between two kills.
SELECT
    s.character_key AS hero,
    s.kills,
    round(s.span_ms / 1000.0, 2) AS seconds,
    r.last_map
FROM kill_streaks s
JOIN fact_run r USING (run_id)
-- On a tie, the faster streak wins.
ORDER BY s.kills DESC, s.span_ms, s.started_ts
LIMIT 10

-- name: bosses
SELECT
    boss_key AS boss,
    count(*) AS fights,
    count_if(outcome = 'died') AS boss_won,
    count_if(outcome = 'defeated') AS boss_lost,
    fights - boss_won - boss_lost AS no_result
FROM fact_boss_encounter
GROUP BY boss
ORDER BY boss_won DESC, fights DESC, boss
LIMIT 10

-- name: map_deaths
SELECT
    map_key AS map,
    count(*) AS visits,
    count_if(ended = 'died') AS deaths,
    round(100.0 * deaths / visits, 1) AS death_pct,
    round(sum(sim_active_s) / 60, 1) AS minutes
FROM fact_stage
GROUP BY map
ORDER BY deaths DESC, map
LIMIT 10

-- name: frame_cost
SELECT
    span AS part,
    round(median(ms), 3) AS median_ms,
    -- One sample in twenty is slower than this.
    round(quantile_cont(ms, 0.95), 3) AS slow_ms,
    -- The window adds up all the parts.
    round(100 * sum(ms) / sum(sum(ms)) OVER (), 1)
        AS share_pct
FROM spans
WHERE origin = 'beat_trace'
GROUP BY part
ORDER BY share_pct DESC, part
LIMIT 10

-- name: tables
-- Every published table with its columns, from the catalog of DuckDB.
SELECT
    table_name,
    string_agg(column_name || ' ' || data_type, ', ' ORDER BY column_index)
        AS column_list
FROM duckdb_columns()
WHERE NOT internal
GROUP BY table_name
ORDER BY table_name

-- name: totals
SELECT count(DISTINCT table_name) AS tables
FROM duckdb_columns()
WHERE NOT internal

-- name: row_counts
-- The catalog has no row count for a Parquet file, so each table has a line here.
SELECT 'alarms_by_class' AS table_name, count(*) AS row_count FROM alarms_by_class
UNION ALL SELECT 'app_state_history', count(*) FROM app_state_history
UNION ALL SELECT 'boss_encounters_by_kind', count(*) FROM boss_encounters_by_kind
UNION ALL SELECT 'build_hero_balance', count(*) FROM build_hero_balance
UNION ALL SELECT 'build_incidents', count(*) FROM build_incidents
UNION ALL SELECT 'build_summary', count(*) FROM build_summary
UNION ALL SELECT 'character_combat', count(*) FROM character_combat
UNION ALL SELECT 'character_usage', count(*) FROM character_usage
UNION ALL SELECT 'clock_skew', count(*) FROM clock_skew
UNION ALL SELECT 'contract_cap_history', count(*) FROM contract_cap_history
UNION ALL SELECT 'contract_reconciliation', count(*) FROM contract_reconciliation
UNION ALL SELECT 'dim_map', count(*) FROM dim_map
UNION ALL SELECT 'dimension_coverage', count(*) FROM dimension_coverage
UNION ALL SELECT 'error_report', count(*) FROM error_report
UNION ALL SELECT 'fact_boss_encounter', count(*) FROM fact_boss_encounter
UNION ALL SELECT 'fact_run', count(*) FROM fact_run
UNION ALL SELECT 'fact_stage', count(*) FROM fact_stage
UNION ALL SELECT 'fetch_status', count(*) FROM fetch_status
UNION ALL SELECT 'frame_time_by_span', count(*) FROM frame_time_by_span
UNION ALL SELECT 'game_summary', count(*) FROM game_summary
UNION ALL SELECT 'gap_explained', count(*) FROM gap_explained
UNION ALL SELECT 'hero_actions', count(*) FROM hero_actions
UNION ALL SELECT 'home_facts', count(*) FROM home_facts
UNION ALL SELECT 'incident_timeline', count(*) FROM incident_timeline
UNION ALL SELECT 'kill_bursts', count(*) FROM kill_bursts
UNION ALL SELECT 'kill_group_sizes', count(*) FROM kill_group_sizes
UNION ALL SELECT 'kill_group_summary', count(*) FROM kill_group_summary
UNION ALL SELECT 'kill_reconciliation', count(*) FROM kill_reconciliation
UNION ALL SELECT 'kill_streaks', count(*) FROM kill_streaks
UNION ALL SELECT 'loss_accounting', count(*) FROM loss_accounting
UNION ALL SELECT 'quarantine', count(*) FROM quarantine
UNION ALL SELECT 'reference_governance', count(*) FROM reference_governance
UNION ALL SELECT 'reference_history', count(*) FROM reference_history
UNION ALL SELECT 'refused_by_reason', count(*) FROM refused_by_reason
UNION ALL SELECT 'run_funnel', count(*) FROM run_funnel
UNION ALL SELECT 'run_kill_events', count(*) FROM run_kill_events
UNION ALL SELECT 'run_outcomes', count(*) FROM run_outcomes
UNION ALL SELECT 'run_pulse', count(*) FROM run_pulse
UNION ALL SELECT 'run_replay', count(*) FROM run_replay
UNION ALL SELECT 'run_scorecard', count(*) FROM run_scorecard
UNION ALL SELECT 'session_context', count(*) FROM session_context
UNION ALL SELECT 'session_summary', count(*) FROM session_summary
UNION ALL SELECT 'sessions', count(*) FROM sessions
UNION ALL SELECT 'spans', count(*) FROM spans
UNION ALL SELECT 'srv_gaps', count(*) FROM srv_gaps
UNION ALL SELECT 'stage_progress', count(*) FROM stage_progress
UNION ALL SELECT 'unknown_values', count(*) FROM unknown_values
UNION ALL SELECT 'warehouse_manifest', count(*) FROM warehouse_manifest
ORDER BY table_name
