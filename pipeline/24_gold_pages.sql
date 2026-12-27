-- Gold layer, part 4 of 4: the replay of a run, the balance per game version, and the
-- row that opens the site. 21_gold_dimensions.sql says what this layer is for.

--------------------------------------------------------------------------------
-- run_replay. One run, drawn from one relation.
--
-- Two kinds of row on one axis. A beat is one pulse of the run and covers t_s to
-- t_end_s. A moment is a point: a kill, a boss met, a boss defeated, a change of
-- stage, the death. seq is the drawing order.
--
-- The axis is the server clock, all of it. An event is placed by arrived_ts, which
-- 10_typed.sql moves from the page clock to the server clock, and a beat by srv.
-- The page clock is not in this relation, because a page a minute slow would draw
-- its kills before its run. run_kill_events.ts has it, for the gap between kills.
--
-- t_s starts at the first beat of the run, up to a second after the player did. An
-- event from inside that second reads 0. The last events of a run arrive after its
-- last beat, so a moment can lie past duration_s.
--
-- kills_so_far counts every kind of kill from the ring, so it ends on kill_events
-- and not on the HUD counter. state, map_key, boss_key, phase and hp on a moment
-- are what the last beat said, or the first beat when none came before.
--------------------------------------------------------------------------------
CREATE OR REPLACE TABLE run_replay AS
WITH beats AS (
    SELECT run_id, srv AS at_srv, held_s, 'beat' AS row_kind,
           -- place orders the rows of one millisecond: the events a beat drained,
           -- the beat, then what the beat was the first to show.
           2 AS place,
           struct_pack(state := state, map_key := map, boss_key := boss_key, hp := hp,
                       phase := CASE WHEN state IN ('boss_entrance', 'boss_fight') THEN 'boss'
                                     WHEN is_run_state THEN 'play'
                                     ELSE 'pause' END) AS seen
    FROM run_pulse
),
deaths AS (
    -- The run says that he died. The event says when. Without it the last beat is
    -- the latest moment that is known.
    SELECT r.run_id, coalesce(max(e.arrived_ts), any_value(r.ended_srv)) AS at_srv
    FROM fact_run r
    LEFT JOIN run_events e ON e.run_id = r.run_id AND e.message = 'GAME_OVER'
    WHERE r.outcome = 'died'
    GROUP BY r.run_id
),
moments AS (
    SELECT run_id, arrived_ts AS at_srv, 1 AS place, 'kill' AS moment, victim AS detail
    FROM run_kill_events
    UNION ALL
    SELECT run_id, defeated_srv, 1, 'boss defeated', boss_key
    FROM fact_boss_encounter WHERE defeated
    UNION ALL
    SELECT run_id, started_srv, 3, 'stage change', map_key
    FROM fact_stage WHERE stage_seq > 1
    UNION ALL
    SELECT run_id, started_srv, 4, 'boss met', boss_key
    FROM fact_boss_encounter
    UNION ALL
    SELECT run_id, at_srv, 5, 'death', NULL
    FROM deaths
),
drawn AS (
    SELECT run_id, at_srv, held_s, row_kind, place, seen,
           CAST(NULL AS VARCHAR) AS moment, CAST(NULL AS VARCHAR) AS detail
    FROM beats
    UNION ALL
    SELECT run_id, at_srv, 0, 'moment', place, NULL, moment, detail
    FROM moments
),
ordered AS (
    SELECT run_id, at_srv, held_s, row_kind, moment, detail,
           row_number() OVER w                        AS seq,
           count(*) FILTER (WHERE moment = 'kill') OVER so_far AS kills_so_far,
           coalesce(last_value(seen IGNORE NULLS) OVER so_far,
                    first_value(seen IGNORE NULLS) OVER from_here) AS seen
    FROM drawn
    WINDOW w AS (PARTITION BY run_id ORDER BY at_srv, place, moment, detail),
           so_far AS (PARTITION BY run_id ORDER BY at_srv, place, moment, detail
                      ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW),
           from_here AS (PARTITION BY run_id ORDER BY at_srv, place, moment, detail
                         ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING)
),
timed AS (
    SELECT o.*, greatest(o.at_srv - r.started_srv, 0) / 1000.0 AS t_s
    FROM ordered o
    JOIN fact_run r USING (run_id)
)
SELECT run_id,
       CAST(seq AS INTEGER)            AS seq,
       round(t_s, 3)                   AS t_s,
       round(t_s + held_s, 3)          AS t_end_s,
       row_kind, moment, detail, at_srv,
       seen.state                      AS state,
       seen.phase                      AS phase,
       seen.map_key                    AS map_key,
       seen.boss_key                   AS boss_key,
       CAST(seen.hp AS INTEGER)        AS hp,
       CAST(kills_so_far AS INTEGER)   AS kills_so_far
FROM timed
ORDER BY run_id, seq;

--------------------------------------------------------------------------------
-- Balance and crashes per game version.
--
-- Everything here goes through page_load_build, one row per page load. minutes are
-- time with the simulation clock running, and every rate divides by them.
--------------------------------------------------------------------------------

-- The author throws this error by hand to prove that the recorder catches one. It is
-- a real record, so it stays in every count of records, and it is no fault of the game.
CREATE OR REPLACE MACRO is_self_test(message) AS
    message IS NOT DISTINCT FROM 'Uncaught Error: flight-recorder self-test';

-- One row per version. page_loads sums to warehouse_manifest.sessions. errors counts
-- each error record, and self_tests says how many of them are the author's test.
CREATE OR REPLACE VIEW build_summary AS
WITH opened AS (
    SELECT build, build_seq, min(first_srv) AS first_srv, max(last_srv) AS last_srv,
           count(*) AS page_loads
    FROM page_load_build GROUP BY build, build_seq
),
played AS (
    SELECT b.build, count(*) AS runs, sum(r.sim_active_s) AS sim_active_s,
           sum(r.kill_events) AS kill_events,
           count(*) FILTER (WHERE r.outcome = 'died') AS deaths
    FROM fact_run r JOIN page_load_build b USING (session_id, page_load_seq)
    GROUP BY b.build
),
fought AS (
    SELECT b.build, count(*) AS boss_encounters,
           count(*) FILTER (WHERE e.outcome = 'defeated')   AS boss_defeated,
           count(*) FILTER (WHERE e.outcome = 'died')       AS boss_died,
           count(*) FILTER (WHERE e.outcome = 'unresolved') AS boss_unresolved
    FROM fact_boss_encounter e JOIN page_load_build b USING (session_id, page_load_seq)
    GROUP BY b.build
),
incidents AS (
    SELECT session_id, page_load_seq, 'error' AS incident, CAST(NULL AS VARCHAR) AS class,
           is_self_test(msg) AS self_test
    FROM errors
    UNION ALL
    SELECT session_id, page_load_seq, 'alarm', class, false FROM alarms
),
broke AS (
    SELECT b.build,
           count(*) FILTER (WHERE i.incident = 'error')     AS errors,
           count(*) FILTER (WHERE i.self_test)              AS self_tests,
           count(*) FILTER (WHERE i.incident = 'alarm')     AS alarms,
           count(*) FILTER (WHERE i.class = 'loop-dead')    AS loop_dead_alarms,
           count(*) FILTER (WHERE i.class = 'logic-freeze') AS logic_freeze_alarms,
           count(*) FILTER (WHERE i.class = 'no-frames')    AS no_frames_alarms,
           count(DISTINCT (i.session_id, i.page_load_seq))  AS page_loads_with_incident
    FROM incidents i JOIN page_load_build b USING (session_id, page_load_seq)
    GROUP BY b.build
)
SELECT o.build, o.build_seq, o.first_srv, o.last_srv,
       CAST(o.page_loads AS INTEGER)                              AS page_loads,
       CAST(coalesce(p.runs, 0) AS INTEGER)                       AS runs,
       round(coalesce(p.sim_active_s, 0) / 60, 1)                 AS minutes_played,
       CAST(coalesce(p.kill_events, 0) AS INTEGER)                AS kill_events,
       round(p.kill_events * 60.0 / nullif(p.sim_active_s, 0), 1) AS kills_per_min,
       CAST(coalesce(p.deaths, 0) AS INTEGER)                     AS deaths,
       round(100.0 * p.deaths / p.runs, 1)                        AS death_pct,
       CAST(coalesce(f.boss_encounters, 0) AS INTEGER)            AS boss_encounters,
       CAST(coalesce(f.boss_defeated, 0) AS INTEGER)              AS boss_defeated,
       CAST(coalesce(f.boss_died, 0) AS INTEGER)                  AS boss_died,
       CAST(coalesce(f.boss_unresolved, 0) AS INTEGER)            AS boss_unresolved,
       round(100.0 * f.boss_defeated / f.boss_encounters, 1)      AS boss_defeated_pct,
       CAST(coalesce(k.errors, 0) AS INTEGER)                     AS errors,
       CAST(coalesce(k.self_tests, 0) AS INTEGER)                 AS self_tests,
       CAST(coalesce(k.alarms, 0) AS INTEGER)                     AS alarms,
       CAST(coalesce(k.loop_dead_alarms, 0) AS INTEGER)           AS loop_dead_alarms,
       CAST(coalesce(k.logic_freeze_alarms, 0) AS INTEGER)        AS logic_freeze_alarms,
       CAST(coalesce(k.no_frames_alarms, 0) AS INTEGER)           AS no_frames_alarms,
       CAST(coalesce(k.page_loads_with_incident, 0) AS INTEGER)   AS page_loads_with_incident
FROM opened o
LEFT JOIN played p USING (build)
LEFT JOIN fought f USING (build)
LEFT JOIN broke k USING (build)
ORDER BY o.build_seq;

-- One row per version and hero, plus `every build`, which lists each documented
-- hero. A boss fight counts for the hero who fought it.
CREATE OR REPLACE VIEW build_hero_balance AS
WITH hits AS (
    SELECT run_id, count(*) AS hits_taken
    FROM run_events WHERE message = 'PLAYER_HIT' GROUP BY run_id
),
fights AS (
    SELECT run_id, count(*) AS boss_encounters,
           count(*) FILTER (WHERE outcome = 'defeated')   AS boss_defeated,
           count(*) FILTER (WHERE outcome = 'died')       AS boss_died,
           count(*) FILTER (WHERE outcome = 'unresolved') AS boss_unresolved
    FROM fact_boss_encounter GROUP BY run_id
),
runs AS (
    SELECT b.build, b.build_seq, r.character_key, r.outcome, r.sim_active_s, r.kill_events, h.hits_taken,
           f.boss_encounters, f.boss_defeated, f.boss_died, f.boss_unresolved
    FROM fact_run r
    JOIN page_load_build b USING (session_id, page_load_seq)
    LEFT JOIN hits h USING (run_id)
    LEFT JOIN fights f USING (run_id)
),
counted AS (
    SELECT CASE WHEN grouping(build) = 1 THEN 'every build' ELSE build END AS build,
           CASE WHEN grouping(build) = 1 THEN 0 ELSE build_seq END         AS build_seq,
           character_key,
           count(*)                                 AS runs,
           sum(sim_active_s)                        AS sim_active_s,
           sum(kill_events)                         AS kill_events,
           count(*) FILTER (WHERE outcome = 'died') AS deaths,
           coalesce(sum(hits_taken), 0)             AS hits_taken,
           coalesce(sum(boss_encounters), 0)        AS boss_encounters,
           coalesce(sum(boss_defeated), 0)          AS boss_defeated,
           coalesce(sum(boss_died), 0)              AS boss_died,
           coalesce(sum(boss_unresolved), 0)        AS boss_unresolved
    FROM runs
    GROUP BY GROUPING SETS ((build, build_seq, character_key), (character_key))
),
wanted AS (
    SELECT build, build_seq, character_key FROM counted
    UNION
    SELECT 'every build', 0, character_key FROM dim_character
)
SELECT w.build,
       CAST(w.build_seq AS INTEGER)                               AS build_seq,
       w.character_key,
       CAST(coalesce(c.runs, 0) AS INTEGER)                       AS runs,
       round(coalesce(c.sim_active_s, 0) / 60, 1)                 AS minutes_played,
       round(c.sim_active_s / c.runs, 1)                          AS avg_run_sim_s,
       CAST(coalesce(c.kill_events, 0) AS INTEGER)                AS kill_events,
       round(c.kill_events * 60.0 / nullif(c.sim_active_s, 0), 1) AS kills_per_min,
       CAST(coalesce(c.deaths, 0) AS INTEGER)                     AS deaths,
       round(100.0 * c.deaths / c.runs, 1)                        AS death_pct,
       CAST(coalesce(c.hits_taken, 0) AS INTEGER)                 AS hits_taken,
       round(c.hits_taken * 60.0 / nullif(c.sim_active_s, 0), 2)  AS hits_taken_per_min,
       CAST(coalesce(c.boss_encounters, 0) AS INTEGER)            AS boss_encounters,
       CAST(coalesce(c.boss_defeated, 0) AS INTEGER)              AS boss_defeated,
       CAST(coalesce(c.boss_died, 0) AS INTEGER)                  AS boss_died,
       CAST(coalesce(c.boss_unresolved, 0) AS INTEGER)            AS boss_unresolved,
       round(100.0 * c.boss_defeated / nullif(c.boss_encounters, 0), 1) AS boss_defeated_pct
FROM wanted w
LEFT JOIN counted c USING (build, build_seq, character_key)
ORDER BY w.build_seq, w.character_key;

-- One row per version and distinct fault, so a crash that hit ten players is one
-- line with ten beside it. The message and the place together name an error.
CREATE OR REPLACE VIEW build_incidents AS
WITH incidents AS (
    SELECT session_id, page_load_seq, srv, 'error' AS incident, msg AS what,
           nullif(top_location, '') AS location
    FROM errors
    UNION ALL
    SELECT session_id, page_load_seq, srv, 'alarm', class, NULL
    FROM alarms
)
SELECT b.build, b.build_seq, i.incident, i.what, i.location,
       is_self_test(i.what)                                            AS self_test,
       CAST(count(*) AS INTEGER)                                       AS times,
       CAST(count(DISTINCT (i.session_id, i.page_load_seq)) AS INTEGER) AS page_loads,
       min(i.srv) AS first_srv,
       max(i.srv) AS last_srv
FROM incidents i
JOIN page_load_build b USING (session_id, page_load_seq)
GROUP BY b.build, b.build_seq, i.incident, i.what, i.location
ORDER BY b.build_seq, times DESC, i.incident, i.what;

--------------------------------------------------------------------------------
-- home_facts. The whole warehouse in one row, for the page that opens the site.
--
-- It counts nothing itself where another relation already does, so Home cannot
-- disagree with the page that explains the number. The two hero and map counts are
-- of documented members, so played never passes documented.
--------------------------------------------------------------------------------
CREATE OR REPLACE VIEW home_facts AS
SELECT CAST(c.landed_records AS INTEGER)      AS landed_records,
       CAST(c.clean_records AS INTEGER)       AS clean_records,
       CAST(c.quarantined_records AS INTEGER) AS quarantined_records,
       CAST(c.flagged_records AS INTEGER)     AS flagged_records,
       c.reconciles,
       CAST(m.sessions AS INTEGER)            AS page_loads,
       (SELECT CAST(count(DISTINCT (session_id, page_load_seq)) AS INTEGER)
          FROM sessions WHERE origin_kind = 'public')       AS public_page_loads,
       m.first_srv,
       m.last_srv,
       CAST(g.runs AS INTEGER)                AS runs,
       g.minutes_played,
       g.kill_events,
       g.deaths,
       (SELECT CAST(count(*) AS INTEGER) FROM build_hero_balance
         WHERE build = 'every build' AND runs > 0
           AND character_key IN (SELECT character_key FROM dim_character)) AS heroes_played,
       (SELECT CAST(count(*) AS INTEGER) FROM dim_character) AS heroes_documented,
       (SELECT CAST(count(*) AS INTEGER) FROM stage_progress
         WHERE mode_key = 'every mode' AND in_contract AND runs_reached > 0) AS maps_reached,
       (SELECT CAST(count(*) AS INTEGER) FROM dim_map)       AS maps_documented,
       g.boss_encounters,
       g.boss_defeated,
       m.errors,
       m.alarms,
       m.gaps,
       (SELECT CAST(count(*) AS INTEGER) FROM gap_causes
         WHERE explanation IN ('page stopped without a goodbye',
                               'VISIBLE THROUGHOUT, not explained by throttling'))
                                                            AS unexplained_gaps,
       CAST(coalesce(l.events_received, 0) AS BIGINT)       AS events_received,
       -- BIGINT, because the page sends the ids and two of them can be far apart.
       CAST(coalesce(l.events_lost_by_id_gap, 0) AS BIGINT) AS events_lost,
       (SELECT CAST(count(*) AS INTEGER) FROM unknown_values) AS unknown_values,
       (SELECT CAST(count(DISTINCT build) AS INTEGER) FROM page_load_build
         WHERE names_a_version(build)) AS builds,
       -- The version that arrived last. The newest page load can be an old page in a cache.
       (SELECT arg_max(build, build_seq) FROM page_load_build
         WHERE names_a_version(build)) AS latest_build
FROM contract_reconciliation c, warehouse_manifest m, game_summary g, loss_accounting l;
