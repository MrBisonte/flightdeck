-- The page /trust. Each query reads published files only.

-- name: records
SELECT landed_records AS arrived,
       clean_records AS accepted,
       quarantined_records AS refused,
       CASE WHEN reconciles THEN 'The two add up to the number that arrived.'
            ELSE 'The two do not add up. Do not trust this build.'
       END AS verdict
FROM contract_reconciliation

-- name: one_run
-- The run where the server clock and the game clock differ most.
SELECT character_key AS hero,
       kill_events AS kills,
       duration_s / 60 AS server_minutes,
       sim_active_s / 60 AS game_minutes,
       kill_events / (duration_s / 60) AS kills_per_server_minute,
       kill_events / (sim_active_s / 60) AS kills_per_game_minute
FROM fact_run
WHERE kill_events > 0 AND sim_active_s > 0 AND duration_s > 0
ORDER BY duration_s - sim_active_s DESC, run_id
LIMIT 1

-- name: clock_lanes
-- The same run. Each row is one stretch in which that clock runs.
WITH chosen AS (
  SELECT run_id, started_srv, duration_s
  FROM fact_run
  WHERE kill_events > 0 AND sim_active_s > 0 AND duration_s > 0
  ORDER BY duration_s - sim_active_s DESC, run_id
  LIMIT 1
),
beats AS (
  SELECT (p.srv - c.started_srv) / 1000.0 AS from_s,
         least((p.srv - c.started_srv) / 1000.0 + p.held_s, c.duration_s) AS to_s,
         p.is_run_state AS runs,
         row_number() OVER (ORDER BY p.srv) - row_number() OVER (PARTITION BY p.is_run_state ORDER BY p.srv) AS stretch
  FROM run_pulse p
  JOIN chosen c USING (run_id)
)
SELECT 'Server clock' AS clock, 0.0 AS from_minute, round(duration_s / 60, 3) AS to_minute
FROM chosen
UNION ALL
SELECT 'Game clock', round(min(from_s) / 60, 3), round(max(to_s) / 60, 3)
FROM beats
WHERE runs
GROUP BY stretch
ORDER BY clock DESC, from_minute

-- name: skew
-- Arrival time minus the time that the browser wrote on the record.
WITH opened AS (
  SELECT origin_kind,
         count(*) AS page_loads,
         median(hello_srv - hello_wall)::BIGINT AS usual_ms
  FROM sessions
  GROUP BY origin_kind
)
SELECT CASE origin_kind
         WHEN 'local' THEN 'A local test server'
         WHEN 'public' THEN 'The public game'
         WHEN 'private' THEN 'A private network'
         WHEN 'masked' THEN 'An address that is not published'
         ELSE 'An address that is not in the list'
       END AS game_served_from,
       o.page_loads,
       o.usual_ms || ' ms' AS usual,
       CASE WHEN s.skew_max_ms >= 3600000 THEN round(s.skew_max_ms / 3600000, 1) || ' hours'
            WHEN s.skew_max_ms >= 60000 THEN round(s.skew_max_ms / 60000, 1) || ' minutes'
            WHEN s.skew_max_ms >= 1000 THEN round(s.skew_max_ms / 1000, 1) || ' s'
            ELSE s.skew_max_ms || ' ms'
       END AS largest
FROM clock_skew s
JOIN opened o USING (origin_kind)
ORDER BY o.page_loads DESC, origin_kind

-- name: refusals
-- One row per reason. The 10 reasons with the most records.
SELECT records,
       CASE reason
         WHEN 'orphan_record_no_hello' THEN 'It arrived before any page said hello in its log file. Usually the page was open before the server started that file.'
         WHEN 'required_field_missing' THEN 'A field that the contract requires is empty, or holds the wrong type.'
         WHEN 'srv_missing' THEN 'It has no arrival time. A line that a crash cut in half looks like this.'
         WHEN 'events_per_beat_over_cap' THEN 'It holds more game events than the recorder can put in one record.'
         WHEN 'events_per_bye_over_cap' THEN 'It is a goodbye with more game events than the recorder can put in one.'
         WHEN 'trace_frames_over_cap' THEN 'It reports on more frames than the recorder can measure at a time.'
         ELSE 'It breaks a rule that this page does not describe yet. The name of the rule is below.'
       END AS why,
       reason,
       landed_pct AS share
FROM refused_by_reason
ORDER BY records DESC, reason, relation
LIMIT 10

-- name: copy_job
SELECT CASE
         WHEN last_success_at IS NULL THEN 'This build has no copy from the game server. It reads the recordings in the source code.'
         ELSE 'The last complete copy was on ' || strftime(epoch_ms(epoch_ms(last_success_at)), '%-d %B %Y')
           || '. It copied ' || recordings_copied || CASE recordings_copied WHEN 1 THEN ' recording' ELSE ' recordings' END
           || ' and refused ' || recordings_refused || '.'
       END AS last_copy
FROM fetch_status

-- name: flags
SELECT flagged_records AS records,
       CASE flagged_records WHEN 1 THEN 'record holds' ELSE 'records hold' END
         || ' a value that the contract does not name.' AS sentence
FROM contract_reconciliation

-- name: unknown
-- The 10 unknown values in the most records.
SELECT CASE field
         WHEN 'char' THEN 'hero'
         WHEN 'kind' THEN 'record kind'
         WHEN 'alarm_class' THEN 'alarm'
         WHEN 'origin' THEN 'page address'
         WHEN 'event' THEN 'game event'
         ELSE field
       END AS field,
       value,
       records,
       strftime(epoch_ms(last_srv), '%-d %b %Y') AS last_seen
FROM unknown_values
ORDER BY records DESC, field, value
LIMIT 10

-- name: silences
-- A silence is more than 3 seconds between two records of one log file.
-- vis is the state of the tab. A record that opens a page has no vis.
WITH causes (cause_seq, cause) AS (
  VALUES (1, 'Tab hidden, about one record a minute'),
         (2, 'Tab hidden, another length'),
         (3, 'Until a new page opened'),
         (4, 'No explanation')
),
explained AS (
  SELECT g.gap_s,
         CASE
           WHEN g.prev_vis = 'hidden' AND g.vis = 'hidden' AND g.gap_s BETWEEN 30 AND 70 THEN 1
           WHEN g.prev_vis = 'hidden' OR g.vis = 'hidden' THEN 2
           WHEN EXISTS (SELECT 1 FROM sessions s WHERE s.session_id = g.session_id AND s.hello_srv = g.srv) THEN 3
           ELSE 4
         END AS cause_seq
  FROM srv_gaps g
)
SELECT c.cause,
       count(gap_s) AS silences,
       count(*) FILTER (gap_s < 30) AS under_half_a_minute,
       count(*) FILTER (gap_s BETWEEN 30 AND 70) AS about_a_minute,
       count(*) FILTER (gap_s > 70 AND gap_s <= 600) AS up_to_ten_minutes,
       count(*) FILTER (gap_s > 600 AND gap_s <= 3600) AS up_to_an_hour,
       count(*) FILTER (gap_s > 3600) AS over_an_hour
FROM causes c
LEFT JOIN explained e USING (cause_seq)
GROUP BY c.cause_seq, c.cause
ORDER BY c.cause_seq

-- name: silence_total
-- Unexplained: the tab was not hidden, and no new page opened.
WITH checked AS (
  SELECT coalesce(g.prev_vis, '') <> 'hidden'
           AND coalesce(g.vis, '') <> 'hidden'
           AND NOT EXISTS (SELECT 1 FROM sessions s WHERE s.session_id = g.session_id AND s.hello_srv = g.srv) AS unexplained
  FROM srv_gaps g
)
SELECT count(*) AS silences,
       CASE count(*) WHEN 1 THEN 'silence is' ELSE 'silences are' END || ' longer than three seconds.' AS sentence,
       CASE count(*) FILTER (unexplained)
         WHEN 0 THEN 'Each one has an explanation.'
         WHEN 1 THEN 'One has no explanation, and it stays in the list.'
         ELSE count(*) FILTER (unexplained) || ' have no explanation, and they stay in the list.'
       END AS open_question
FROM checked

-- name: losses
-- The game numbers its events 1, 2, 3 on each page. A number that never arrives is a loss.
SELECT coalesce(events_received, 0)::BIGINT AS received,
       CASE coalesce(events_lost_by_id_gap, 0)
         WHEN 0 THEN 'No number is missing.'
         WHEN 1 THEN 'One number is missing.'
         ELSE events_lost_by_id_gap::BIGINT || ' numbers are missing.'
       END AS lost
FROM loss_accounting

-- name: counter
SELECT count(*) AS runs,
       count(*) FILTER (agrees) AS equal_runs
FROM kill_reconciliation
