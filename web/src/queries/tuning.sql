-- The page /tuning. A rate from few runs or few fights says little, so each query marks
-- it as `too few`. The minimum and the list limits stand in `rule`, and test/tuning.test.ts
-- checks that every query uses the same ones.

-- name: rule
SELECT 10 AS min_runs,
       10 AS min_fights,
       4 AS newest_groups,
       12 AS newest_versions,
       40 AS newest_fights,
       30 AS newest_faults

-- name: opening
WITH known AS (
    SELECT *, build NOT IN ('before versions', 'no hello record', 'withheld') AS named
    FROM build_summary
),
counted AS (
    SELECT count(*) AS groups,
           count(*) FILTER (WHERE named) AS versions,
           count(*) FILTER (WHERE build = 'before versions') > 0 AS has_older,
           coalesce((SELECT any_value(runs) FROM home_facts), 0) AS runs,
           coalesce((SELECT any_value(minutes_played) FROM home_facts), 0) AS minutes,
           arg_max(build, build_seq) FILTER (WHERE named) AS newest
    FROM known
)
SELECT groups,
       has_older,
       newest,
       runs || CASE runs WHEN 1 THEN ' run' ELSE ' runs' END AS runs_text,
       minutes || ' minutes' AS minutes_text,
       CASE
         WHEN groups = 0 THEN 'No recordings yet'
         WHEN groups = 1 THEN 'One group of recordings, so nothing to compare'
         WHEN versions = 0 THEN 'No recording names its version'
         WHEN versions = 1 THEN '1 version, and recordings that name none'
         WHEN versions < groups THEN versions || ' versions, and recordings that name none'
         ELSE versions || ' versions'
       END AS headline
FROM counted

-- name: play
WITH newest AS (
    SELECT build, build_seq, runs, minutes_played
    FROM build_summary
    ORDER BY build_seq DESC
    LIMIT 4 -- newest_groups
)
SELECT build,
       runs || CASE runs WHEN 1 THEN ' run' ELSE ' runs' END AS runs_text,
       minutes_played || ' minutes' AS minutes_text
FROM newest
ORDER BY build_seq

-- name: versions
WITH rule AS (
    SELECT 10 AS min_runs, 10 AS min_fights
),
newest AS (
    SELECT *
    FROM build_summary
    ORDER BY build_seq DESC
    LIMIT 12 -- newest_versions
)
SELECT build,
       'since ' || strftime(epoch_ms(first_srv), '%-d %b %Y') AS first_seen,
       runs,
       minutes_played || ' minutes' AS minutes_text,
       minutes_played,
       CASE WHEN runs = 0 THEN 'none' WHEN runs < min_runs THEN 'too few' ELSE 'enough' END AS run_sample,
       kills_per_min,
       death_pct,
       CASE runs WHEN 0 THEN 'no runs'
         ELSE deaths || ' of ' || runs || CASE runs WHEN 1 THEN ' run' ELSE ' runs' END
       END AS deaths_of,
       boss_defeated_pct,
       CASE boss_encounters WHEN 0 THEN 'no fights'
         ELSE boss_defeated || ' of ' || boss_encounters || CASE boss_encounters WHEN 1 THEN ' fight' ELSE ' fights' END
       END AS defeated_of,
       CASE WHEN boss_encounters = 0 THEN 'none' WHEN boss_encounters < min_fights THEN 'too few' ELSE 'enough' END AS fight_sample,
       errors - self_tests AS errors,
       'and ' || alarms || CASE alarms WHEN 1 THEN ' alarm' ELSE ' alarms' END AS alarms_text
FROM newest, rule
ORDER BY build_seq

-- name: heroes
WITH rule AS (
    SELECT 10 AS min_runs, 10 AS min_fights
)
SELECT character_key AS hero,
       runs,
       CASE runs WHEN 0 THEN 'no runs yet' ELSE minutes_played || ' minutes' END AS minutes_text,
       CASE WHEN runs = 0 THEN 'none' WHEN runs < min_runs THEN 'too few' ELSE 'enough' END AS run_sample,
       kills_per_min,
       hits_taken_per_min,
       death_pct,
       CASE runs WHEN 0 THEN 'no runs yet'
         ELSE deaths || ' of ' || runs || CASE runs WHEN 1 THEN ' run' ELSE ' runs' END
       END AS deaths_of,
       boss_defeated_pct,
       CASE boss_encounters WHEN 0 THEN 'no fights yet'
         ELSE boss_defeated || ' of ' || boss_encounters || CASE boss_encounters WHEN 1 THEN ' fight' ELSE ' fights' END
       END AS defeated_of,
       CASE WHEN boss_encounters = 0 THEN 'none' WHEN boss_encounters < min_fights THEN 'too few' ELSE 'enough' END AS fight_sample
FROM build_hero_balance, rule
WHERE build = 'every build'
ORDER BY runs DESC, hero
LIMIT 20 -- a log can hold any name, and a page has a weight limit

-- name: heroes_headline
WITH rule AS (
    SELECT 10 AS min_runs
),
counted AS (
    SELECT count(*) AS heroes,
           count(*) FILTER (WHERE runs >= min_runs) AS enough,
           any_value(min_runs) AS min_runs
    FROM build_hero_balance, rule
    WHERE build = 'every build'
)
SELECT enough || ' of ' || heroes || CASE heroes WHEN 1 THEN ' hero ' ELSE ' heroes ' END
       || CASE enough WHEN 1 THEN 'has ' ELSE 'have ' END || min_runs || ' runs or more' AS headline
FROM counted
WHERE heroes > 0

-- name: hero_versions
WITH rule AS (
    SELECT 10 AS min_runs, 10 AS min_fights
),
newest AS (
    SELECT build, build_seq
    FROM build_summary
    ORDER BY build_seq DESC
    LIMIT 4 -- newest_groups
),
played AS (
    SELECT character_key, runs AS all_runs
    FROM build_hero_balance
    WHERE build = 'every build' AND runs > 0
),
pairs AS (
    SELECT p.character_key, p.all_runs, n.build, n.build_seq, b.runs,
           b.kills_per_min, b.hits_taken_per_min, b.deaths, b.death_pct,
           coalesce(b.boss_encounters, 0) AS fights, b.boss_defeated, b.boss_defeated_pct
    FROM played p
    CROSS JOIN newest n
    JOIN build_hero_balance b ON b.build = n.build AND b.character_key = p.character_key
    WHERE b.runs > 0
)
SELECT character_key AS hero,
       build,
       runs,
       CASE WHEN runs < min_runs THEN 'too few' ELSE 'enough' END AS run_sample,
       kills_per_min,
       hits_taken_per_min,
       death_pct,
       deaths || ' of ' || runs || CASE runs WHEN 1 THEN ' run' ELSE ' runs' END AS deaths_of,
       boss_defeated_pct,
       CASE fights WHEN 0 THEN 'no fights'
         ELSE boss_defeated || ' of ' || fights || CASE fights WHEN 1 THEN ' fight' ELSE ' fights' END
       END AS defeated_of,
       CASE WHEN fights = 0 THEN 'none' WHEN fights < min_fights THEN 'too few' ELSE 'enough' END AS fight_sample
FROM pairs, rule
ORDER BY all_runs DESC, hero, build_seq
LIMIT 80

-- name: hero_versions_absent
-- The played heroes that nobody picked in a version. No row when there is none.
WITH newest AS (
    SELECT build, build_seq, runs
    FROM build_summary
    ORDER BY build_seq DESC
    LIMIT 4 -- newest_groups
),
absent AS (
    SELECT n.build_seq, string_agg(p.character_key, ', ' ORDER BY p.character_key) || ' in ' || n.build AS part
    FROM newest n
    JOIN build_hero_balance p ON p.build = 'every build' AND p.runs > 0
    LEFT JOIN build_hero_balance b ON b.build = n.build AND b.character_key = p.character_key
    WHERE n.runs > 0 AND coalesce(b.runs, 0) = 0
    GROUP BY n.build_seq, n.build
)
SELECT 'Not played: ' || string_agg(part, '; ' ORDER BY build_seq) || '.' AS sentence
FROM absent
HAVING count(*) > 0

-- name: bosses
WITH rule AS (
    SELECT 10 AS min_fights
),
-- An unresolved fight stopped with the recording, so its length is not the length of a fight.
finished AS (
    SELECT boss_key, count(*) AS fights,
           median(sim_active_s) AS median_s, max(sim_active_s) AS longest_s
    FROM fact_boss_encounter
    WHERE outcome <> 'unresolved'
    GROUP BY boss_key
)
SELECT replace(replace(b.boss_key, 'crowking', 'crow_king'), '_', ' ') AS boss,
       CASE WHEN b.in_contract THEN b.description ELSE 'not in the contract' END AS about,
       b.encounters AS fights,
       CASE WHEN b.encounters = 0 THEN 'none' WHEN b.encounters < min_fights THEN 'too few' ELSE 'enough' END AS fight_sample,
       round(100.0 * b.died / nullif(b.encounters, 0), 1) AS boss_won_pct,
       CASE b.encounters WHEN 0 THEN 'no fights yet'
         ELSE b.died || ' of ' || b.encounters || CASE b.encounters WHEN 1 THEN ' fight' ELSE ' fights' END
       END AS boss_won_of,
       round(100.0 * b.defeated / nullif(b.encounters, 0), 1) AS hero_won_pct,
       CASE b.encounters WHEN 0 THEN 'no fights yet'
         ELSE b.defeated || ' of ' || b.encounters || CASE b.encounters WHEN 1 THEN ' fight' ELSE ' fights' END
       END AS hero_won_of,
       b.unresolved,
       round(f.median_s) AS median_s,
       CASE WHEN f.fights IS NULL THEN 'no finished fight'
         ELSE 'longest ' || CAST(round(f.longest_s) AS INTEGER) || ' s'
       END AS longest_text,
       CASE WHEN f.fights IS NULL THEN 'none' WHEN f.fights < min_fights THEN 'too few' ELSE 'enough' END AS length_sample
FROM boss_encounters_by_kind b
CROSS JOIN rule
LEFT JOIN finished f USING (boss_key)
ORDER BY b.encounters DESC, boss
LIMIT 20

-- name: bosses_headline
WITH counted AS (
    SELECT coalesce(sum(encounters), 0) AS fights, coalesce(sum(died), 0) AS lost
    FROM boss_encounters_by_kind
)
SELECT fights,
       CASE fights WHEN 0 THEN 'No boss fight yet'
         ELSE 'The boss won ' || lost || ' of ' || fights || CASE fights WHEN 1 THEN ' fight' ELSE ' fights' END
       END AS headline
FROM counted

-- name: fight_lengths
WITH finished AS (
    SELECT replace(replace(boss_key, 'crowking', 'crow_king'), '_', ' ') AS boss, sim_active_s, encounter_id,
           CASE outcome WHEN 'defeated' THEN 'hero' ELSE 'boss' END AS winner,
           count(*) OVER (PARTITION BY boss_key) AS fights,
           row_number() OVER (PARTITION BY boss_key ORDER BY started_srv DESC, encounter_id) AS newest_first
    FROM fact_boss_encounter
    WHERE outcome <> 'unresolved'
),
shown AS (
    SELECT * FROM finished WHERE newest_first <= 40 -- newest_fights
),
-- The smallest step that puts 9 of 10 fights in the first 20 steps. A longer fight
-- goes in the step after those, so one long fight does not press the others together.
step AS (
    SELECT coalesce(min(s.seconds), 600) AS seconds
    FROM (SELECT unnest([5, 10, 20, 30, 60, 120, 300]) AS seconds) s
    WHERE s.seconds * 20 > (SELECT quantile_cont(sim_active_s, 0.9) FROM shown)
),
stepped AS (
    SELECT boss, winner, fights, encounter_id,
           CAST(least(floor(sim_active_s / seconds), 20) * seconds AS INTEGER) AS from_s,
           CAST(seconds AS INTEGER) AS seconds
    FROM shown, step
)
SELECT boss, from_s, from_s + seconds AS to_s,
       CASE WHEN from_s = 20 * seconds THEN from_s || ' s or more'
            ELSE from_s || ' to ' || (from_s + seconds) || ' s' END AS length_text,
       winner,
       row_number() OVER (PARTITION BY boss, from_s ORDER BY winner DESC, encounter_id) AS place
FROM stepped
ORDER BY fights DESC, boss, from_s, place
LIMIT 400

-- name: faults_headline
WITH faults AS (
    -- An error with withheld text can be any error, so it is not a kind of its own.
    SELECT count(DISTINCT (incident, what, location)) FILTER (WHERE what <> 'withheld') AS kinds,
           coalesce(sum(times) FILTER (WHERE what = 'withheld'), 0) AS unnamed,
           coalesce(sum(times), 0) AS times
    FROM build_incidents
    WHERE NOT self_test
),
newest AS (
    SELECT build, errors - self_tests AS errors, alarms, page_loads
    FROM build_summary
    WHERE build NOT IN ('before versions', 'no hello record', 'withheld')
    ORDER BY build_seq DESC
    LIMIT 1
)
SELECT kinds,
       CASE
         WHEN times = 0 THEN 'No error and no alarm'
         WHEN unnamed = 0 THEN kinds || CASE kinds WHEN 1 THEN ' fault' ELSE ' different faults' END
              || ', seen ' || CASE times WHEN 1 THEN 'once' ELSE times || ' times' END
         WHEN kinds = 0 THEN unnamed || CASE unnamed WHEN 1 THEN ' error' ELSE ' errors' END || ' with no published text'
         ELSE kinds || CASE kinds WHEN 1 THEN ' known fault' ELSE ' known faults' END
              || ', and ' || unnamed || CASE unnamed WHEN 1 THEN ' error' ELSE ' errors' END || ' with no published text'
       END AS headline,
       build AS newest,
       errors || CASE errors WHEN 1 THEN ' error' ELSE ' errors' END AS errors_text,
       alarms || CASE alarms WHEN 1 THEN ' alarm' ELSE ' alarms' END AS alarms_text,
       page_loads || CASE page_loads WHEN 1 THEN ' page load' ELSE ' page loads' END AS page_loads_text
FROM faults LEFT JOIN newest ON true

-- name: faults
SELECT i.what,
       CASE WHEN i.self_test THEN 'the author made it, so it is not in the count'
         ELSE coalesce(i.location, CASE i.incident WHEN 'alarm' THEN 'an alarm has no file' ELSE 'file not recorded' END)
       END AS place,
       i.build,
       CASE WHEN i.self_test THEN 'deliberate test' ELSE i.incident END AS kind,
       i.times,
       i.page_loads || ' of ' || s.page_loads AS page_loads_of
FROM build_incidents i
JOIN build_summary s USING (build)
ORDER BY i.build_seq DESC, i.times DESC, i.incident DESC, i.what, place
LIMIT 30 -- newest_faults
