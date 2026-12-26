-- The page /play. What happened in the recorded runs.

-- name: totals
SELECT runs,
       CASE runs WHEN 1 THEN 'run' ELSE 'runs' END           AS runs_word,
       CAST(round(minutes_played) AS INTEGER)                AS minutes,
       CASE CAST(round(minutes_played) AS INTEGER)
         WHEN 1 THEN 'minute of play' ELSE 'minutes of play' END AS minutes_word,
       kill_events                                           AS kills,
       CASE kill_events WHEN 1 THEN 'kill' ELSE 'kills' END  AS kills_word
FROM game_summary

-- name: replay_runs
-- The best run of each hero: the most kills. rank_by_kills and then run_id settle a tie.
-- The five best of those. run_no is the key of the query replay.
WITH best_of_hero AS (
    SELECT rank_by_kills, run_id, character_key, kill_events, outcome, last_map, started_srv
    FROM run_scorecard
    QUALIFY row_number() OVER (PARTITION BY character_key ORDER BY rank_by_kills, run_id) = 1
),
health AS (
    SELECT run_id, max(hp) AS most_hp, 'Health, starts at ' || arg_min(hp, seq) AS hp_text
    FROM run_replay
    GROUP BY run_id
)
SELECT CAST(row_number() OVER (ORDER BY rank_by_kills, run_id) AS INTEGER) AS run_no,
       character_key                                          AS hero_key,
       upper(left(character_key, 1)) || replace(substr(character_key, 2), '_', ' ') AS hero,
       kill_events                                            AS kills,
       kill_events || CASE kill_events WHEN 1 THEN ' kill' ELSE ' kills' END AS kills_text,
       'Kills, ' || kill_events || ' at the end'              AS kills_label,
       most_hp,
       hp_text,
       outcome = 'died'                                       AS died,
       CASE outcome
         WHEN 'died' THEN 'died'
         WHEN 'won' THEN 'won the game'
         WHEN 'left to menu' THEN 'left to the menu'
         WHEN 'unresolved, page load ended first' THEN 'no ending in the log'
         ELSE outcome
       END                                                    AS ending,
       strftime(epoch_ms(started_srv), '%-d %b %Y')           AS day
FROM best_of_hero
JOIN health USING (run_id)
ORDER BY rank_by_kills, run_id
LIMIT 5

-- name: replay
-- The best run of each hero, as a drawing needs it. Three steps:
--   1. A clock for the drawing. A pause, or one record that covers a gap, that is
--      longer than 5 s counts as 5 s. Every other second counts in full.
--   2. Rows to a tenth of a second. Kills of the same tenth are one row. A run over
--      a minute long has 600 steps, so a long run does not make a heavy page.
--   3. Only rows where a value changes. The lines are steps, so they lose nothing.
-- A track row holds the values from x_s on. A moment row is one line of the story.
WITH best_of_hero AS (
    SELECT rank_by_kills, run_id, outcome
    FROM run_scorecard
    QUALIFY row_number() OVER (PARTITION BY character_key ORDER BY rank_by_kills, run_id) = 1
    ORDER BY rank_by_kills, run_id
    LIMIT 5
),
picked AS (
    SELECT run_id, outcome, CAST(row_number() OVER (ORDER BY rank_by_kills, run_id) AS INTEGER) AS run_no
    FROM best_of_hero
),
beats AS (
    SELECT run_id, seq, t_s, t_end_s, phase,
           row_number() OVER (PARTITION BY run_id ORDER BY seq) AS beat_no,
           row_number() OVER (PARTITION BY run_id, phase = 'pause' ORDER BY seq) AS kind_no
    FROM run_replay
    JOIN picked USING (run_id)
    WHERE row_kind = 'beat'
),
-- One pause is one stretch. Every other beat is a stretch of its own.
stretches AS (
    SELECT run_id, seq, t_s, t_end_s,
           least(1, 5 / nullif(sum(t_end_s - t_s) OVER (
               PARTITION BY run_id, phase = 'pause',
                            CASE WHEN phase = 'pause' THEN beat_no - kind_no ELSE beat_no END), 0)) AS speed
    FROM beats
),
clock AS (
    SELECT run_id, seq, t_s, t_end_s, speed,
           coalesce(sum((t_end_s - t_s) * speed) OVER (
               PARTITION BY run_id ORDER BY seq ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS x_s
    FROM stretches
),
-- A moment takes its place inside the beat before it.
under_beat AS (
    SELECT p.run_no, p.outcome, r.*,
           last_value(c.t_s IGNORE NULLS)     OVER so_far AS beat_s,
           last_value(c.t_end_s IGNORE NULLS) OVER so_far AS beat_end_s,
           last_value(c.speed IGNORE NULLS)   OVER so_far AS speed,
           last_value(c.x_s IGNORE NULLS)     OVER so_far AS beat_x_s
    FROM run_replay r
    JOIN picked p USING (run_id)
    LEFT JOIN clock c ON c.run_id = r.run_id AND c.seq = r.seq
    WINDOW so_far AS (PARTITION BY r.run_id ORDER BY r.seq ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
),
placed AS (
    SELECT *,
           coalesce(beat_x_s + (least(t_s, beat_end_s) - beat_s) * coalesce(speed, 1)
                             + greatest(t_s - beat_end_s, 0), 0)     AS x_s,
           coalesce(beat_x_s + (beat_end_s - beat_s) * coalesce(speed, 1), 0) AS beat_end_x_s,
           upper(left(map_key, 1)) || replace(substr(map_key, 2), '_', ' ') AS map
    FROM (SELECT * REPLACE (coalesce(map_key, 'not recorded') AS map_key) FROM under_beat)
),
run_ends AS (
    SELECT run_no,
           -- A death ends the run, and a kill can land just after it. Any other ending
           -- is the end of the last beat.
           CASE WHEN bool_or(coalesce(moment, '') = 'death') THEN max(x_s) FILTER (WHERE row_kind = 'moment')
                ELSE max(greatest(x_s, beat_end_x_s)) END AS x_s
    FROM placed
    GROUP BY run_no
),
tenths AS (
    SELECT run_no,
           CAST(least(round(x_s * 10 / step) * step, last_tenth) AS INTEGER) AS tenth,
           arg_max(kills_so_far, seq) AS kills,
           arg_max(hp, seq)           AS hp,
           arg_max(phase, seq)        AS phase,
           arg_max(map_key, seq)      AS map_key,
           arg_max(map, seq)          AS map,
           count(*) FILTER (WHERE moment = 'kill') AS kills_here
    FROM placed
    JOIN (SELECT run_no, round(x_s * 10) AS last_tenth, greatest(1, ceil(x_s * 10 / 600)) AS step
          FROM run_ends) USING (run_no)
    GROUP BY run_no, tenth
),
track AS (
    SELECT run_no, tenth, kills, hp, phase, map_key, map, kills_here
    FROM tenths
    WINDOW w AS (PARTITION BY run_no ORDER BY tenth)
    QUALIFY row_number() OVER w = 1
         OR kills_here > 0
         OR hp      IS DISTINCT FROM lag(hp) OVER w
         OR phase   IS DISTINCT FROM lag(phase) OVER w
         OR map_key IS DISTINCT FROM lag(map_key) OVER w
),
fights AS (
    SELECT p.run_no, e.started_srv, e.boss_key, e.outcome,
           replace(replace(e.boss_key, 'crowking', 'crow_king'), '_', ' ') AS boss
    FROM fact_boss_encounter e
    JOIN picked p USING (run_id)
),
story AS (
    SELECT p.run_no, p.x_s, p.seq, p.moment, p.kills_so_far AS kills, p.hp, p.detail AS subject_key,
           CASE p.moment
             WHEN 'stage change'  THEN 'Entered the '
             WHEN 'boss defeated' THEN 'Defeated the '
             ELSE 'Met the '
           END || replace(replace(coalesce(p.detail, 'next map'), 'crowking', 'crow_king'), '_', ' ') AS story,
           p.moment = 'boss met' AND coalesce(f.outcome = 'defeated', false) AS defeated_later
    FROM placed p
    LEFT JOIN fights f ON f.run_no = p.run_no AND f.started_srv = p.at_srv AND f.boss_key = p.detail
                      AND p.moment = 'boss met'
    WHERE p.moment IN ('stage change', 'boss defeated', 'boss met')
),
endings AS (
    SELECT p.run_no,
           any_value(e.x_s)                     AS x_s,
           max(p.seq) + 1                       AS seq,
           arg_max(p.kills_so_far, p.seq)       AS kills,
           arg_max(p.hp, p.seq)                 AS hp,
           any_value(p.outcome)                 AS outcome,
           arg_max(replace(p.map_key, '_', ' '), p.seq) AS last_map,
           any_value(k.killer)                  AS killer
    FROM placed p
    JOIN run_ends e USING (run_no)
    LEFT JOIN (SELECT run_no, max(boss) AS killer
               FROM fights WHERE outcome = 'died' GROUP BY run_no) k USING (run_no)
    GROUP BY p.run_no
),
every_row AS (
    SELECT run_no, tenth / 10 AS x_s, 0 AS place, tenth AS seq, 'track' AS row_kind,
           CAST(NULL AS VARCHAR) AS moment, CAST(NULL AS VARCHAR) AS subject_key, CAST(NULL AS VARCHAR) AS story,
           false AS defeated_later, kills, hp, phase, map_key,
           map || CASE phase WHEN 'boss' THEN ', boss fight' WHEN 'pause' THEN ', paused' ELSE '' END AS place_text,
           kills_here
    FROM track
    UNION ALL
    SELECT run_no, round(x_s, 1), 1, seq, 'moment', moment, subject_key, story,
           defeated_later, kills, hp, NULL, NULL, NULL, NULL
    FROM story
    UNION ALL
    SELECT run_no, round(x_s, 1), 1, seq, 'moment', 'end', NULL,
           CASE outcome
             WHEN 'died' THEN 'Died ' || coalesce('against the ' || killer, 'in the ' || last_map)
             WHEN 'won' THEN 'Won the game'
             WHEN 'left to menu' THEN 'Left to the menu, alive'
             WHEN 'unresolved, page load ended first' THEN 'The log stops here, with no ending'
             ELSE 'Ended: ' || outcome
           END,
           false, kills, hp, NULL, NULL, NULL, NULL
    FROM endings
)
SELECT run_no,
       row_kind,
       x_s,
       CAST(floor(x_s / 60) AS INTEGER) || ':' || lpad(CAST(CAST(floor(x_s) AS INTEGER) % 60 AS VARCHAR), 2, '0') AS clock,
       moment, subject_key, story, defeated_later,
       kills, hp, phase, map_key,
       place_text                      AS place,
       CAST(kills_here AS INTEGER)     AS kills_here
FROM every_row
ORDER BY run_no, every_row.place, x_s, seq

-- name: boards
-- Three rankings, the first five runs of each. t_50_kills_s is seconds from the
-- start of the run to 50 crows on the counter of the game, pauses included. A run
-- with fewer has no place. kills_per_min leaves pauses out.
WITH ranked AS (
    SELECT 'most kills' AS board, rank_by_kills AS place, CAST(kill_events AS DOUBLE) AS score,
           kill_events || CASE kill_events WHEN 1 THEN ' kill' ELSE ' kills' END AS score_text, run_id
    FROM run_scorecard
    UNION ALL
    SELECT 'fastest to 50', rank_by_50_kills, t_50_kills_s,
           printf('%.1f s', t_50_kills_s), run_id
    FROM run_scorecard
    WHERE rank_by_50_kills IS NOT NULL
    UNION ALL
    SELECT 'best rate', rank_by_kills_per_min, kills_per_min,
           printf('%.1f a minute', kills_per_min), run_id
    FROM run_scorecard
    WHERE kills_per_min > 0
)
SELECT board, place,
       character_key AS hero_key,
       upper(left(character_key, 1)) || replace(substr(character_key, 2), '_', ' ') AS hero,
       score_text,
       coalesce(round(100 * score / nullif(max(score) OVER (PARTITION BY board), 0), 1), 0) AS bar_pct,
       CASE board WHEN 'best rate' THEN CAST(round(sim_active_s) AS INTEGER) || ' s played'
                  ELSE strftime(epoch_ms(started_srv), '%-d %b %Y') END AS about
FROM ranked
JOIN run_scorecard USING (run_id)
WHERE place <= 5
ORDER BY board, place

-- name: top_runs
-- The ten runs with the most kills, with every figure of the three rankings.
SELECT rank_by_kills || '. ' || replace(character_key, '_', ' ') AS hero,
       strftime(epoch_ms(started_srv), '%-d %b %Y') AS day,
       kill_events, crow_kills, skeleton_kills, soldier_kills,
       kills_per_min, t_50_kills_s,
       sim_active_s,
       replace(last_map, '_', ' ') AS last_map,
       CASE outcome WHEN 'unresolved, page load ended first' THEN 'no ending in the log' ELSE outcome END AS ending
FROM run_scorecard
ORDER BY rank_by_kills, run_id
LIMIT 10

-- name: hero_count
SELECT count(*) FILTER (WHERE runs > 0) || ' of ' || count(*) || ' heroes '
         || CASE count(*) FILTER (WHERE runs > 0) WHEN 1 THEN 'has' ELSE 'have' END || ' a recorded run' AS title
FROM character_usage

-- name: heroes
-- Every documented hero. The bars share one scale: the hero with the most kills is 100.
WITH best AS (
    SELECT character_key, max(kill_events) AS best_kills
    FROM run_scorecard
    GROUP BY character_key
)
SELECT u.character_key                                   AS hero_key,
       upper(left(u.character_key, 1)) || replace(substr(u.character_key, 2), '_', ' ') AS hero,
       u.runs,
       u.runs || CASE u.runs WHEN 1 THEN ' run' ELSE ' runs' END AS runs_text,
       coalesce(c.kills, 0)                              AS kills,
       coalesce(c.kills, 0) || CASE c.kills WHEN 1 THEN ' kill' ELSE ' kills' END AS kills_text,
       b.best_kills,
       c.kills_per_min,
       nullif(c.crow_kills, 0)     || CASE c.crow_kills     WHEN 1 THEN ' crow'     ELSE ' crows' END     AS crows_text,
       nullif(c.skeleton_kills, 0) || CASE c.skeleton_kills WHEN 1 THEN ' skeleton' ELSE ' skeletons' END AS skeletons_text,
       nullif(c.soldier_kills, 0)  || CASE c.soldier_kills  WHEN 1 THEN ' soldier'  ELSE ' soldiers' END  AS soldiers_text,
       round(100.0 * c.crow_kills     / nullif(max(c.kills) OVER (), 0), 1) AS crow_pct,
       round(100.0 * c.skeleton_kills / nullif(max(c.kills) OVER (), 0), 1) AS skeleton_pct,
       round(100.0 * c.soldier_kills  / nullif(max(c.kills) OVER (), 0), 1) AS soldier_pct
FROM character_usage u
LEFT JOIN character_combat c USING (character_key)
LEFT JOIN best b USING (character_key)
ORDER BY u.runs DESC, kills DESC, hero
LIMIT 12

-- name: actions
-- What each hero with a run did. uses is NULL when the game sends no event for the
-- action. That is not a zero: the log cannot show it. The first 12 actions of a hero.
SELECT character_key AS hero_key,
       label,
       leaves_event,
       CASE WHEN NOT leaves_event THEN 'The log cannot show it'
            WHEN uses = 0 THEN 'never used'
            WHEN uses = 1 THEN '1 time'
            ELSE uses || ' times'
       END AS uses_text,
       CASE WHEN leaves_event THEN coalesce(runs_used, 0) || ' of ' || runs || CASE runs WHEN 1 THEN ' run' ELSE ' runs' END END AS runs_text,
       round(100.0 * runs_used / nullif(runs, 0), 1) AS runs_used_pct
FROM hero_actions
WHERE runs > 0
QUALIFY row_number() OVER (PARTITION BY character_key ORDER BY slot_seq NULLS LAST, action_key <> 'any_ultimate', label) <= 12
ORDER BY hero_key, slot_seq NULLS LAST, action_key <> 'any_ultimate', label

-- name: action_notes
-- What a count leaves out. Only the actions that have a note.
SELECT upper(left(character_key, 1)) || replace(substr(character_key, 2), '_', ' ') || ', ' || lower(label) AS action,
       note,
       coalesce('Event ' || source_event, 'No event') AS counted_from
FROM hero_actions
WHERE note IS NOT NULL
ORDER BY character_key, slot_seq, label
LIMIT 40

-- name: fights
SELECT CASE WHEN g.boss_encounters = 0 THEN 'No boss fight is on record yet'
            ELSE 'Players won ' || g.boss_defeated || ' of ' || g.boss_encounters
                 || CASE g.boss_encounters WHEN 1 THEN ' boss fight' ELSE ' boss fights' END
       END AS title,
       f.runs || ' of ' || g.runs || CASE g.runs WHEN 1 THEN ' run' ELSE ' runs' END AS runs_text
FROM game_summary g
CROSS JOIN run_funnel f
WHERE f.step = 'met a boss'

-- name: bosses
-- Every documented boss, and any other the log names. The 12 with the most fights.
-- Seconds are time with the game clock running. The median, because one long fight
-- moves an average of four. Only finished fights: an unresolved one stopped with the
-- recording, so its length is not the length of a fight.
WITH lengths AS (
    SELECT boss_key, CAST(round(median(sim_active_s)) AS INTEGER) AS median_s
    FROM fact_boss_encounter WHERE outcome <> 'unresolved' GROUP BY boss_key
)
SELECT boss_key,
       upper(left(boss_key, 1)) || substr(replace(replace(boss_key, 'crowking', 'crow_king'), '_', ' '), 2) AS boss,
       CASE WHEN in_contract THEN description ELSE 'not in the contract' END AS about,
       encounters,
       CASE encounters WHEN 0 THEN 'Nobody met it yet'
                       WHEN 1 THEN '1 fight' ELSE encounters || ' fights' END AS fights_text,
       defeated, died, unresolved,
       round(100.0 * defeated   / nullif(encounters, 0), 1) AS defeated_pct,
       round(100.0 * died       / nullif(encounters, 0), 1) AS died_pct,
       round(100.0 * unresolved / nullif(encounters, 0), 1) AS unresolved_pct,
       'median ' || median_s || ' s a finished fight' AS length_text
FROM boss_encounters_by_kind
LEFT JOIN lengths USING (boss_key)
ORDER BY encounters DESC, boss
LIMIT 12

-- name: past_first
SELECT CASE WHEN count(*) = 0 THEN 'No run is on record yet'
            ELSE count(*) FILTER (WHERE maps_visited > 1) || ' of ' || count(*)
                 || CASE count(*) WHEN 1 THEN ' run' ELSE ' runs' END || ' reached a second map'
       END AS title
FROM run_scorecard

-- name: funnel
-- The steps on the way to a win, as the pipeline counts them. Each bar is a share of all runs.
SELECT upper(left(step, 1)) || substr(step, 2) AS step,
       runs_pct,
       runs || ' of ' || started || CASE started WHEN 1 THEN ' run' ELSE ' runs' END AS runs_text
FROM (SELECT *, first_value(runs) OVER (ORDER BY step_seq) AS started FROM run_funnel)
WHERE started > 0
ORDER BY step_seq

-- name: run_endings
WITH ends AS (
    SELECT row_number() OVER (ORDER BY runs DESC, outcome) AS place,
           count(*) OVER () AS kinds,
           runs,
           CASE WHEN outcome = 'died' THEN 'ended in a death'
                WHEN outcome = 'won' THEN 'won'
                WHEN outcome = 'left to menu' THEN 'went back to the menu'
                WHEN outcome LIKE 'unresolved%' THEN CASE runs WHEN 1 THEN 'has' ELSE 'have' END || ' no ending in the log'
                ELSE 'ended with: ' || outcome
           END AS words
    FROM run_outcomes
    WHERE runs > 0
)
SELECT string_agg(CASE WHEN place > 1 AND place = kinds THEN 'and ' ELSE '' END || runs
                  || CASE WHEN place > 1 THEN ' ' WHEN runs = 1 THEN ' run ' ELSE ' runs ' END || words,
                  ', ' ORDER BY place) || '.' AS sentence
FROM ends
HAVING count(*) > 0

-- name: maps
-- Every documented map, and any other the log names. The 12 that most runs reached.
-- A visit is one stay on a map. Its ending is a death, a win, the next map, the menu
-- or a log that stops.
SELECT map_key,
       upper(left(map_key, 1)) || replace(substr(map_key, 2), '_', ' ') AS map,
       CASE WHEN in_contract THEN description ELSE 'not in the contract' END AS about,
       runs_reached,
       reached_pct,
       runs_reached || ' of ' || runs || CASE runs WHEN 1 THEN ' run' ELSE ' runs' END AS reached_text,
       coalesce(nullif(concat_ws(', ',
           nullif(died, 0)         || ' died here',
           nullif(moved_on, 0)     || ' moved on',
           nullif(won, 0)          || ' won',
           nullif(left_to_menu, 0) || ' left to the menu',
           nullif(unresolved, 0)   || ' with no ending in the log'), ''), 'Nobody got here yet') AS endings,
       CAST(round(avg_sim_active_s) AS INTEGER) || ' s a visit on average' AS length_text
FROM stage_progress
WHERE mode_key = 'every mode'
ORDER BY runs_reached DESC, map
LIMIT 12

-- name: groups
-- burst: kills that follow each other within 50 ms. streak: within 1 s.
SELECT group_kind,
       CASE WHEN biggest IS NULL THEN 'No kill is on record yet'
            WHEN group_kind = 'burst' THEN 'The biggest hit made ' || biggest || CASE biggest WHEN 1 THEN ' kill' ELSE ' kills' END || ' at once'
            ELSE 'The longest streak has ' || biggest || CASE biggest WHEN 1 THEN ' kill' ELSE ' kills' END
       END AS title,
       CASE WHEN biggest > 60 THEN 60 ELSE biggest END AS marks,
       'by the ' || replace(biggest_by, '_', ' ') || ', first to last kill in ' || biggest_span_ms || ' ms' AS about,
       multi_kills_pct
FROM kill_group_summary
WHERE character_key = 'every hero'
ORDER BY group_kind

-- name: burst_sizes
-- Each kill counts once, in the size of the burst it came in.
SELECT kills_in_group, groups, kills, kills_pct
FROM kill_group_sizes
WHERE group_kind = 'burst'
ORDER BY kills_in_group

-- name: streak_sizes
-- Each kill counts once, in the size of the streak it came in.
SELECT kills_in_group, groups, kills, kills_pct
FROM kill_group_sizes
WHERE group_kind = 'streak'
ORDER BY kills_in_group

-- name: hero_groups
SELECT replace(character_key, '_', ' ') AS hero,
       max(biggest)   FILTER (WHERE group_kind = 'burst')  AS biggest_burst,
       max(avg_kills) FILTER (WHERE group_kind = 'burst')  AS kills_per_burst,
       max(biggest)   FILTER (WHERE group_kind = 'streak') AS longest_streak,
       max(avg_kills) FILTER (WHERE group_kind = 'streak') AS kills_per_streak
FROM kill_group_summary
WHERE character_key <> 'every hero'
GROUP BY character_key
ORDER BY biggest_burst DESC, hero
LIMIT 12
