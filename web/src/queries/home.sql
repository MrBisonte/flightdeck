-- The home page. Every list has a LIMIT, or comes from a list in the contract.

-- name: feed
-- The newest record, and the last success of the daily job that copies recordings.
SELECT f.last_srv AS newest_ms,
       strftime(epoch_ms(f.last_srv), '%Y-%m-%dT%H:%M:%SZ') AS newest_iso,
       strftime(epoch_ms(f.last_srv), '%-d %B %Y, %H:%M UTC') AS newest_text,
       epoch_ms(j.last_success_at) AS job_ms,
       strftime(epoch_ms(epoch_ms(j.last_success_at)), '%-d %B %Y, %H:%M UTC') AS job_text,
       CASE WHEN j.last_success_at IS NULL THEN NULL
            WHEN coalesce(j.recordings_copied, 0) = 0 THEN 'It copied no new recording.'
            WHEN j.recordings_copied = 1 THEN 'It copied 1 new recording.'
            ELSE format('It copied {:,} new recordings.', j.recordings_copied)
       END AS job_result
FROM home_facts AS f
CROSS JOIN fetch_status AS j

-- name: records
-- Every record that arrived either passed the contract or was refused.
SELECT landed_records, clean_records, quarantined_records
FROM home_facts

-- name: refusals
-- Why the contract refused a record. The six most frequent reasons.
SELECT records,
       CASE reason
         WHEN 'orphan_record_no_hello' THEN 'arrived before the page said hello'
         WHEN 'srv_missing' THEN 'had no arrival time from the server'
         WHEN 'required_field_missing' THEN 'had a required field missing'
         WHEN 'events_per_beat_over_cap' THEN 'held more events than one record can hold'
         WHEN 'events_per_bye_over_cap' THEN 'held more events than a goodbye can hold'
         WHEN 'trace_frames_over_cap' THEN 'held a frame trace over the maximum length'
         ELSE 'broke the rule "' || replace(reason, '_', ' ') || '"'
       END AS what_was_wrong
FROM refused_by_reason
ORDER BY records DESC, reason
LIMIT 6

-- name: wizard_bolts
-- hero_actions counts what a hero did, and has one row for the bolt of the wizard.
-- His broom has its own row, so it is not in this count. A mark in the drawing
-- stands for 1, 2, 5, 10 ... bolts, so there are never more than 90 marks.
WITH wizard AS (
    SELECT CAST(coalesce(sum(uses), 0) AS INTEGER) AS bolts
    FROM hero_actions
    WHERE character_key = 'wizard' AND action_key = 'bolt'
),
scale AS (
    SELECT min(step) AS bolts_per_mark
    FROM wizard, unnest([1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 100000]) AS u (step)
    WHERE bolts <= 90 * step
)
SELECT bolts,
       CASE WHEN bolts = 1 THEN 'magic bolt' ELSE 'magic bolts' END AS bolts_word,
       CAST(ceil(bolts / bolts_per_mark) AS INTEGER) AS marks,
       CASE WHEN bolts_per_mark = 1 THEN 'One mark is 1 bolt.'
            ELSE format('One mark is {:,} bolts.', bolts_per_mark)
       END AS mark_text
FROM wizard CROSS JOIN scale

-- name: kill_counter
-- The counter on the game screen beside the crow kills in the event log.
SELECT CAST(count(*) AS INTEGER) AS runs,
       CAST(count(*) FILTER (WHERE agrees) AS INTEGER) AS agreeing_runs,
       CASE WHEN count(*) = 0 THEN 'There is no run to compare yet.'
            ELSE format('The counter equals the crow kills in the event log in {:,} of {:,} {}.',
                        count(*) FILTER (WHERE agrees), count(*),
                        CASE WHEN count(*) = 1 THEN 'run' ELSE 'runs' END)
       END AS result
FROM kill_reconciliation

-- name: kills_by_kind
-- Kills by kind, from the event log. A mark stands for 1, 2, 5, 10 ... kills,
-- the same for every kind, so there are at most 90 marks and one more per kind.
WITH kinds AS (
    SELECT 1 AS kind_seq, 'crow' AS victim, coalesce(sum(crow_kills), 0) AS kills FROM fact_run
    UNION ALL
    SELECT 2, 'skeleton', coalesce(sum(skeleton_kills), 0) FROM fact_run
    UNION ALL
    SELECT 3, 'soldier', coalesce(sum(soldier_kills), 0) FROM fact_run
),
scale AS (
    SELECT min(step) AS kills_per_mark
    FROM (SELECT sum(kills) AS total FROM kinds), unnest([1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 100000]) AS u (step)
    WHERE total <= 90 * step
)
SELECT victim,
       CAST(kills AS INTEGER) AS kills,
       CASE WHEN kills = 1 THEN victim ELSE victim || 's' END AS victim_word,
       CASE victim WHEN 'crow' THEN 'on the counter' ELSE 'not on the counter' END AS on_counter,
       CAST(ceil(kills / kills_per_mark) AS INTEGER) AS marks,
       CASE WHEN kills_per_mark = 1 THEN 'One drawing is 1 kill.'
            ELSE format('One drawing is {:,} kills.', kills_per_mark)
       END AS mark_text
FROM kinds CROSS JOIN scale
WHERE kills > 0
ORDER BY kind_seq

-- name: boss_total
SELECT boss_encounters, boss_defeated,
       CASE WHEN boss_encounters = 0 THEN 'No boss fight yet'
            ELSE format('{:,} of {:,} boss fights won', boss_defeated, boss_encounters)
       END AS headline
FROM home_facts

-- name: bosses
-- The six bosses with the most fights. A bar is as long as the number of fights.
SELECT boss_key,
       CASE boss_key WHEN 'crowking' THEN 'Crow king'
            ELSE upper(left(boss_key, 1)) || replace(substr(boss_key, 2), '_', ' ')
       END AS boss,
       encounters,
       defeated,
       format('{:,} of {:,} won', defeated, encounters) AS result,
       round(100.0 * encounters / max(encounters) OVER (), 2) AS fights_width_pct,
       round(100.0 * defeated / encounters, 2) AS won_pct
FROM boss_encounters_by_kind
WHERE encounters > 0
ORDER BY encounters DESC, boss_key
LIMIT 6

-- name: run_total
SELECT runs,
       CASE WHEN runs = 1 THEN 'run' ELSE 'runs' END AS runs_word,
       CASE WHEN runs = 0 THEN 'Nobody has played yet.'
            WHEN runs <= 10 THEN 'Every run, newest first.'
            ELSE 'The 10 newest runs, newest first.'
       END AS list_rule,
       CAST(round(minutes_played) AS INTEGER) AS minutes,
       CASE WHEN round(minutes_played) = 1 THEN 'minute' ELSE 'minutes' END AS minutes_word,
       kill_events AS kills,
       CASE WHEN kill_events = 1 THEN 'kill' ELSE 'kills' END AS kills_word,
       deaths,
       CASE WHEN deaths = 1 THEN 'death' ELSE 'deaths' END AS deaths_word
FROM home_facts

-- name: runs
-- The 10 newest runs. "Played" is the time with the game clock running, so a
-- pause does not count. A bar is a share of the best run in this list.
WITH newest AS (
    SELECT character_key AS hero_key,
           started_srv, run_id, outcome, sim_active_s,
           crow_kills, skeleton_kills, soldier_kills, kill_events
    FROM fact_run
    ORDER BY started_srv DESC, run_id DESC
    LIMIT 10
),
clock AS (
    SELECT *, CAST(round(coalesce(sim_active_s, 0)) AS INTEGER) AS played_s,
           nullif(max(kill_events) OVER (), 0) AS most_kills
    FROM newest
)
SELECT hero_key,
       upper(left(hero_key, 1)) || replace(substr(hero_key, 2), '_', ' ') AS hero,
       strftime(epoch_ms(started_srv), '%-d %b %Y') AS day,
       crow_kills, skeleton_kills, soldier_kills,
       kill_events AS kills,
       coalesce(round(100.0 * crow_kills / most_kills, 2), 0) AS crow_width_pct,
       coalesce(round(100.0 * skeleton_kills / most_kills, 2), 0) AS skeleton_width_pct,
       coalesce(round(100.0 * soldier_kills / most_kills, 2), 0) AS soldier_width_pct,
       CASE WHEN played_s < 60 THEN format('{} s', played_s)
            WHEN played_s < 3600 THEN format('{} min {:02d} s', played_s // 60, played_s % 60)
            ELSE format('{} h {:02d} min', played_s // 3600, played_s % 3600 // 60)
       END AS played,
       outcome = 'died' AS died,
       CASE outcome
         WHEN 'unresolved, page load ended first' THEN 'No ending in the log'
         ELSE upper(left(outcome, 1)) || substr(outcome, 2)
       END AS ending
FROM clock
ORDER BY started_srv DESC, run_id DESC

-- name: hero_total
SELECT CASE
         WHEN heroes_played = 0 THEN 'No hero has a recorded run yet.'
         WHEN heroes_played = heroes_documented THEN 'Every hero has a recorded run.'
         WHEN heroes_played = 1 THEN format('One of the {} heroes has a recorded run. A grey hero waits for the first one.', heroes_documented)
         ELSE format('{} of the {} heroes have recorded runs. A grey hero waits for the first one.', heroes_played, heroes_documented)
       END AS headline
FROM home_facts

-- name: heroes
-- Each hero in the contract, with the most kills of every kind in one run.
WITH best AS (
    SELECT character_key, max(kill_events) AS best_kills
    FROM fact_run
    GROUP BY character_key
)
SELECT u.character_key AS hero_key,
       upper(left(u.character_key, 1)) || replace(substr(u.character_key, 2), '_', ' ') AS hero,
       u.runs > 0 AS played,
       CASE WHEN u.runs = 0 THEN 'No run yet'
            WHEN u.runs = 1 THEN '1 run'
            ELSE format('{:,} runs', u.runs)
       END AS runs_text,
       CASE WHEN u.runs = 0 THEN NULL
            WHEN b.best_kills = 1 THEN 'Best: 1 kill'
            ELSE format('Best: {:,} kills', coalesce(b.best_kills, 0))
       END AS best_text
FROM character_usage AS u
LEFT JOIN best AS b USING (character_key)
ORDER BY u.runs DESC, u.character_key
