-- Gold layer, part 3 of 4: the numbers per hero, boss, map and run.
-- 21_gold_dimensions.sql says what this layer is for.

--------------------------------------------------------------------------------
-- Metric views. The site reads these, and every number it shows comes from
-- here rather than from a query a page invented.
--
-- best_kills, max_kills, min_kills and avg_kills below read fact_run.kills, the
-- HUD counter, so they count crows only. fact_run.kill_events is every kill.
--------------------------------------------------------------------------------
CREATE OR REPLACE VIEW game_summary AS
SELECT count(*)                              AS runs,
       count(DISTINCT character_key) FILTER (WHERE character_key <> 'not recorded')
                                             AS characters_played,
       (SELECT count(DISTINCT map) FROM run_pulse) AS maps_played,
       round(sum(duration_s), 1)             AS total_wall_s,
       round(sum(sim_active_s), 1)           AS total_sim_s,
       round(avg(duration_s), 1)             AS avg_run_wall_s,
       round(avg(sim_active_s), 1)           AS avg_run_sim_s,
       max(duration_s)                       AS max_run_wall_s,
       min(kills)                            AS min_kills,
       max(kills)                            AS max_kills,
       round(avg(kills), 1)                  AS avg_kills,
       -- The totals the pages once added up themselves. kill_events is every kind.
       round(coalesce(sum(sim_active_s), 0) / 60, 1)                            AS minutes_played,
       CAST(coalesce(sum(kill_events), 0) AS INTEGER)                           AS kill_events,
       CAST(count(*) FILTER (WHERE outcome = 'died') AS INTEGER)                AS deaths,
       (SELECT CAST(count(*) AS INTEGER) FROM fact_boss_encounter)              AS boss_encounters,
       (SELECT CAST(count(*) FILTER (WHERE outcome = 'defeated') AS INTEGER)
          FROM fact_boss_encounter)                                             AS boss_defeated,
       (SELECT CAST(count(*) FILTER (WHERE outcome = 'died') AS INTEGER)
          FROM fact_boss_encounter)                                             AS boss_died,
       (SELECT CAST(count(*) FILTER (WHERE outcome = 'unresolved') AS INTEGER)
          FROM fact_boss_encounter)                                             AS boss_unresolved,
       -- The runs in which the HUD counter and the crow events say the same.
       CAST(count(*) FILTER (WHERE kills = crow_kills) AS INTEGER)              AS runs_counter_agrees
FROM fact_run;

-- FULL, so a character nobody played keeps a row and so does one the reference
-- does not know. The second has no description.
CREATE OR REPLACE VIEW character_usage AS
SELECT coalesce(d.character_key, r.character_key)  AS character_key,
       d.description,
       count(r.run_id)                            AS runs,
       round(coalesce(sum(r.sim_active_s), 0), 1) AS sim_active_s,
       coalesce(max(r.kills), 0)                  AS best_kills,
       round(coalesce(avg(r.kills), 0), 1)        AS avg_kills
FROM dim_character d
FULL JOIN fact_run r ON r.character_key = d.character_key
GROUP BY ALL
ORDER BY runs DESC, character_key;

-- FULL, so a boss nobody met keeps a row and so does one the reference does not
-- know. in_contract tells them apart, and the second has no description.
CREATE OR REPLACE VIEW boss_encounters_by_kind AS
SELECT coalesce(d.boss_key, e.boss_key)                             AS boss_key,
       d.description,
       d.boss_key IS NOT NULL                                       AS in_contract,
       count(e.encounter_id)                                        AS encounters,
       count(*) FILTER (WHERE e.outcome = 'defeated')               AS defeated,
       count(*) FILTER (WHERE e.outcome = 'died')                   AS died,
       count(*) FILTER (WHERE e.outcome = 'unresolved')             AS unresolved,
       round(coalesce(sum(e.sim_active_s), 0), 1)                   AS sim_active_s
FROM dim_boss d
FULL JOIN fact_boss_encounter e ON e.boss_key = d.boss_key
GROUP BY ALL
ORDER BY encounters DESC, boss_key;

CREATE OR REPLACE VIEW run_outcomes AS
SELECT outcome,
       count(*)                    AS runs,
       round(avg(duration_s), 1)   AS avg_wall_s,
       round(avg(sim_active_s), 1) AS avg_sim_s,
       max(kills)                  AS best_kills
FROM fact_run
GROUP BY ALL
ORDER BY runs DESC, outcome;

-- A page shows a total row beside its parts, so the total is a row here. No name
-- from the page can match these labels, because wire_name allows no space.
--
-- How far runs get, per mode and map. `every mode` also lists each documented map
-- nobody reached. runs is every run of the mode, so reached_pct answers "of all
-- the brawls, how many saw the castle". stages counts visits, and the five
-- endings sum to it.
CREATE OR REPLACE VIEW stage_progress AS
WITH visits AS (
    SELECT coalesce(mode_key, 'not recorded') AS mode_key,
           coalesce(map_key, 'not recorded')  AS map_key,
           run_id, ended, sim_active_s, kill_events
    FROM fact_stage
),
counted AS (
    SELECT CASE WHEN grouping(mode_key) = 1 THEN 'every mode' ELSE mode_key END AS mode_key,
           map_key,
           count(DISTINCT run_id)                         AS runs_reached,
           count(*)                                       AS stages,
           count(*) FILTER (WHERE ended = 'moved on')     AS moved_on,
           count(*) FILTER (WHERE ended = 'died')         AS died,
           count(*) FILTER (WHERE ended = 'won')          AS won,
           count(*) FILTER (WHERE ended = 'left to menu') AS left_to_menu,
           count(*) FILTER (WHERE ended LIKE 'unresolved%') AS unresolved,
           sum(sim_active_s)                              AS sim_active_s,
           sum(kill_events)                               AS kill_events
    FROM visits
    GROUP BY GROUPING SETS ((mode_key, map_key), (map_key))
),
runs_of_mode AS (
    SELECT CASE WHEN grouping(mode_key) = 1 THEN 'every mode' ELSE mode_key END AS mode_key,
           count(DISTINCT run_id) AS runs
    FROM visits GROUP BY GROUPING SETS ((mode_key), ())
),
wanted AS (
    SELECT mode_key, map_key FROM counted
    UNION
    SELECT 'every mode', map_key FROM dim_map
)
SELECT w.mode_key,
       w.map_key,
       d.description,
       d.map_key IS NOT NULL                                  AS in_contract,
       CAST(r.runs AS INTEGER)                                AS runs,
       CAST(coalesce(c.runs_reached, 0) AS INTEGER)           AS runs_reached,
       round(100.0 * coalesce(c.runs_reached, 0) / nullif(r.runs, 0), 1) AS reached_pct,
       CAST(coalesce(c.stages, 0) AS INTEGER)                 AS stages,
       CAST(coalesce(c.moved_on, 0) AS INTEGER)               AS moved_on,
       CAST(coalesce(c.died, 0) AS INTEGER)                   AS died,
       CAST(coalesce(c.won, 0) AS INTEGER)                    AS won,
       CAST(coalesce(c.left_to_menu, 0) AS INTEGER)           AS left_to_menu,
       CAST(coalesce(c.unresolved, 0) AS INTEGER)             AS unresolved,
       round(coalesce(c.sim_active_s, 0), 1)                  AS sim_active_s,
       round(c.sim_active_s / nullif(c.stages, 0), 1)         AS avg_sim_active_s,
       CAST(coalesce(c.kill_events, 0) AS INTEGER)            AS kill_events
FROM wanted w
LEFT JOIN counted c USING (mode_key, map_key)
LEFT JOIN runs_of_mode r USING (mode_key)
LEFT JOIN dim_map d ON d.map_key = w.map_key
ORDER BY w.mode_key, runs_reached DESC, w.map_key;

--------------------------------------------------------------------------------
-- Player-facing metric views.
--
-- The views above answer "what happened in the game". These answer what a
-- player would ask: who scored most, how fast, how many at once, how far did
-- the run get. Four of the six read the event ring through run_events, which
-- nothing published had touched before.
--------------------------------------------------------------------------------

-- One row per run, ranked. Every figure a leaderboard needs, at the run grain.
--
-- rank_by_kills and kills_per_min use kill_events, every kill of any kind. The
-- HUD counter in kills counts crows only, so ranking on it would put a run that
-- cleared a castle below one that stayed in the forest.
--
-- t_first_kill_s, t_50_kills_s and max_kills_one_beat read the HUD counter on
-- the pulses, so they time crows only.
--
-- The three other ranks give each run its own number, the earlier run first on a
-- tie, so rank 1 is one run and a page can print it. A run that never reached 50
-- crows has no rank_by_50_kills. A run of a few seconds can lead
-- rank_by_kills_per_min, so show sim_active_s beside it.
CREATE OR REPLACE VIEW run_scorecard AS
WITH timed AS (
    SELECT run_id, srv, state, kills, hp,
           round((srv - min(srv) OVER (PARTITION BY run_id)) / 1000.0, 1)          AS t_s,
           kills - coalesce(lag(kills) OVER (PARTITION BY run_id ORDER BY srv), 0) AS kills_this_beat
    FROM run_pulse
),
seen AS (
    SELECT run_id,
           min(CASE WHEN kills >= 1  THEN t_s END)             AS t_first_kill_s,
           min(CASE WHEN kills >= 50 THEN t_s END)             AS t_50_kills_s,
           min(CASE WHEN state = 'boss_fight' THEN t_s END)    AS t_boss_s,
           max(kills_this_beat)                                AS max_kills_one_beat,
           max(kills)                                          AS kills_on_beats,
           max(hp) - min(hp)                                   AS hp_lost
    FROM timed
    GROUP BY run_id
),
-- fact_run.kills holds the kills of the second in which the player dies, and no beat
-- of the run carries them. Their time is the end of the run.
marks AS (
    SELECT s.run_id, s.t_boss_s, s.hp_lost,
           coalesce(s.t_first_kill_s, CASE WHEN f.kills >= 1  THEN f.duration_s END) AS t_first_kill_s,
           coalesce(s.t_50_kills_s,   CASE WHEN f.kills >= 50 THEN f.duration_s END) AS t_50_kills_s,
           greatest(s.max_kills_one_beat, f.kills - s.kills_on_beats)                AS max_kills_one_beat
    FROM seen s
    JOIN fact_run f USING (run_id)
)
SELECT CAST(rank() OVER (ORDER BY f.kill_events DESC, f.sim_active_s) AS INTEGER) AS rank_by_kills,
       f.run_id,
       f.character_key,
       f.first_map,
       f.maps_visited,
       f.outcome,
       f.kills,
       f.crow_kills,
       f.skeleton_kills,
       f.soldier_kills,
       f.kill_events,
       f.duration_s,
       f.sim_active_s,
       round(f.kill_events * 60.0 / nullif(f.sim_active_s, 0), 1) AS kills_per_min,
       m.t_first_kill_s,
       m.t_50_kills_s,
       m.t_boss_s,
       m.max_kills_one_beat,
       m.hp_lost,
       f.mode_key,
       f.last_map,
       b.build,
       f.started_srv,
       CASE WHEN m.t_50_kills_s IS NOT NULL
            THEN CAST(row_number() OVER (ORDER BY m.t_50_kills_s NULLS LAST,
                                                  f.started_srv, f.run_id) AS INTEGER)
       END AS rank_by_50_kills,
       CASE WHEN f.sim_active_s > 0
            THEN CAST(row_number() OVER (ORDER BY f.kill_events / nullif(f.sim_active_s, 0) DESC NULLS LAST,
                                                  f.started_srv, f.run_id) AS INTEGER)
       END AS rank_by_kills_per_min,
       CAST(row_number() OVER (ORDER BY f.duration_s DESC, f.started_srv, f.run_id) AS INTEGER)
           AS rank_by_duration
FROM fact_run f
JOIN marks m USING (run_id)
JOIN page_load_build b USING (session_id, page_load_seq);

-- A burst is kills that land within 50 ms of each other: one hit, several
-- kills. A streak is kills chained within 1 s. Both are the same window over
-- the same stream, and the gap is the only thing that differs, so the window is
-- written once and the gap is a parameter.
CREATE OR REPLACE MACRO kill_groups(gap_ms) AS TABLE
WITH g AS (
    SELECT *,
           CASE WHEN ts - lag(ts) OVER w > gap_ms OR lag(ts) OVER w IS NULL
                THEN 1 ELSE 0 END AS opens
    FROM run_kill_events
    WINDOW w AS (PARTITION BY run_id ORDER BY ts)
),
n AS (
    SELECT *,
           CAST(sum(opens) OVER (PARTITION BY run_id ORDER BY ts ROWS UNBOUNDED PRECEDING)
                AS INTEGER) AS group_id
    FROM g
)
SELECT run_id,
       character_key,
       group_id,
       CAST(count(*) AS INTEGER) AS kills,
       max(ts) - min(ts)         AS span_ms,
       min(ts)                   AS started_ts
FROM n
GROUP BY run_id, character_key, group_id;

CREATE OR REPLACE VIEW kill_bursts  AS SELECT * FROM kill_groups(50);
CREATE OR REPLACE VIEW kill_streaks AS SELECT * FROM kill_groups(1000);

-- Both kinds of group in one stream, for the two totals below.
CREATE OR REPLACE VIEW kill_groups_by_kind AS
SELECT 'burst' AS group_kind, run_id, character_key, kills, span_ms, started_ts
FROM kill_bursts
UNION ALL
SELECT 'streak', run_id, character_key, kills, span_ms, started_ts
FROM kill_streaks;

-- One row per kind of group and hero, plus `every hero`. multi means two kills or
-- more. biggest_by is the hero of the biggest group, and the tightest one wins a
-- tie, then the earliest.
CREATE OR REPLACE VIEW kill_group_summary AS
WITH kinds AS (
    SELECT * FROM (VALUES ('burst', 50), ('streak', 1000)) AS k (group_kind, gap_ms)
),
counted AS (
    SELECT group_kind,
           CASE WHEN grouping(character_key) = 1 THEN 'every hero' ELSE character_key END
                                                               AS character_key,
           count(*)                                            AS groups,
           count(*) FILTER (WHERE kills >= 2)                  AS multi_groups,
           sum(kills)                                          AS kills,
           sum(kills) FILTER (WHERE kills >= 2)                AS multi_kills,
           arg_max(struct_pack(kills := kills, span_ms := span_ms, hero := character_key),
                   struct_pack(a := kills, b := -span_ms, c := -started_ts)) AS biggest
    FROM kill_groups_by_kind
    GROUP BY GROUPING SETS ((group_kind, character_key), (group_kind))
),
wanted AS (
    SELECT group_kind, character_key FROM counted
    UNION
    SELECT group_kind, 'every hero' FROM kinds
)
SELECT w.group_kind,
       w.character_key,
       k.gap_ms,
       CAST(coalesce(c.groups, 0) AS INTEGER)               AS groups,
       CAST(coalesce(c.multi_groups, 0) AS INTEGER)         AS multi_groups,
       CAST(coalesce(c.kills, 0) AS INTEGER)                AS kills,
       CAST(coalesce(c.multi_kills, 0) AS INTEGER)          AS multi_kills,
       round(100.0 * coalesce(c.multi_kills, 0) / c.kills, 1) AS multi_kills_pct,
       round(c.kills / c.groups, 2)                         AS avg_kills,
       c.biggest.kills                                      AS biggest,
       CAST(c.biggest.span_ms AS INTEGER)                   AS biggest_span_ms,
       c.biggest.hero                                       AS biggest_by
FROM wanted w
JOIN kinds k USING (group_kind)
LEFT JOIN counted c USING (group_kind, character_key)
ORDER BY w.group_kind, w.character_key;

-- How many kills came in groups of one, two, three and so on.
CREATE OR REPLACE VIEW kill_group_sizes AS
SELECT group_kind,
       kills                        AS kills_in_group,
       CAST(count(*) AS INTEGER)    AS groups,
       CAST(sum(kills) AS INTEGER)  AS kills,
       round(100.0 * sum(kills) / sum(sum(kills)) OVER (PARTITION BY group_kind), 1) AS kills_pct
FROM kill_groups_by_kind
GROUP BY group_kind, kills_in_group
ORDER BY group_kind, kills_in_group;

-- Two claims about the same fact, the crows killed in a run. The HUD counter
-- rides on every pulse, the CROW_KILLED events ride on the event ring. Where they
-- disagree, this says so and by how much. Skeletons and soldiers are left out,
-- because the counter never claims them. It reads fact_run rather than
-- recounting, so the number here and the number on the leaderboard cannot drift
-- apart.
CREATE OR REPLACE VIEW kill_reconciliation AS
SELECT run_id,
       character_key,
       maps_visited,
       kills                      AS counter_kills,
       crow_kills                 AS event_kills,
       crow_kills - kills         AS events_minus_counter,
       crow_kills = kills         AS agrees
FROM fact_run;

-- How far each run got. Each step counts the runs that did it at least once, from
-- the fact that holds it: a beat comes once a second and can miss a short screen.
--
-- runs_pct is of the runs that started. The steps are not strictly nested: in waves
-- and in a siege a run can meet a boss and never change the map.
CREATE OR REPLACE VIEW run_funnel AS
WITH steps AS (
    SELECT 'started a run' AS step, 1 AS step_seq, count(*) AS runs FROM fact_run
    UNION ALL
    SELECT 'met a boss', 2, count(DISTINCT run_id) FROM fact_boss_encounter
    UNION ALL
    SELECT 'defeated a boss', 3, count(DISTINCT run_id) FROM fact_boss_encounter WHERE defeated
    UNION ALL
    SELECT 'entered a second stage', 4, count(DISTINCT run_id) FROM fact_stage WHERE stage_seq > 1
    UNION ALL
    SELECT 'won', 5, count(*) FROM fact_run WHERE outcome = 'won'
)
SELECT step,
       step_seq,
       CAST(runs AS INTEGER) AS runs,
       round(100.0 * runs / nullif(max(CASE WHEN step_seq = 1 THEN runs END) OVER (), 0), 1) AS runs_pct
FROM steps
ORDER BY step_seq;

-- Combat profile per character from the event ring, normalised by seconds with
-- the clock running. kills counts the events of all three kinds, not the HUD
-- counter, which counts crows only.
--
-- shots counts WEAPON_FIRED, the player's own. ICE_BOLT_FIRED is an ice skeleton
-- firing at the player, and SOLDIER_SHOT a soldier.
CREATE OR REPLACE VIEW character_combat AS
WITH agg AS (
    SELECT character_key,
           CAST(sum(message = 'WEAPON_FIRED')                      AS INTEGER) AS shots,
           CAST(sum(message = 'ARROW_MISS')                        AS INTEGER) AS misses,
           CAST(sum(message = 'PLAYER_HIT')                        AS INTEGER) AS hits_taken,
           CAST(sum(message = 'PICKUP_TAKEN')                      AS INTEGER) AS pickups,
           CAST(sum(message = 'BOSS_HIT')                          AS INTEGER) AS boss_hits
    FROM run_events
    GROUP BY character_key
),
sim AS (
    SELECT character_key,
           sum(sim_active_s)                    AS sim_s,
           CAST(count(*) AS INTEGER)            AS runs,
           CAST(sum(crow_kills) AS INTEGER)     AS crow_kills,
           CAST(sum(skeleton_kills) AS INTEGER) AS skeleton_kills,
           CAST(sum(soldier_kills) AS INTEGER)  AS soldier_kills,
           CAST(sum(kill_events) AS INTEGER)    AS kills
    FROM fact_run
    GROUP BY character_key
)
SELECT s.character_key,
       s.runs,
       s.sim_s,
       coalesce(a.shots, 0)                                AS shots,
       coalesce(a.misses, 0)                               AS misses,
       s.kills,
       s.crow_kills,
       s.skeleton_kills,
       s.soldier_kills,
       round(s.kills / nullif(a.shots, 0), 2)              AS kills_per_shot,
       round(s.kills * 60.0 / nullif(s.sim_s, 0), 1)       AS kills_per_min,
       coalesce(a.hits_taken, 0)                           AS hits_taken,
       round(coalesce(a.hits_taken, 0) * 60.0 / nullif(s.sim_s, 0), 2) AS hits_taken_per_min,
       coalesce(a.pickups, 0)                              AS pickups,
       coalesce(a.boss_hits, 0)                            AS boss_hits,
       -- Only the archer and the ranger shoot arrows, and only an arrow sends
       -- ARROW_MISS. NULL for the others means "the log cannot say", not "never".
       -- shots counts presses. A volley can miss three times or more, so this is
       -- a rate per 100 shots and not a share: it can pass 100.
       CASE WHEN s.character_key IN ('archer', 'ranger') OR a.misses > 0
            THEN round(100.0 * coalesce(a.misses, 0) / nullif(a.shots, 0), 1)
       END                                                 AS misses_per_100_shots
FROM sim s
LEFT JOIN agg a USING (character_key)
ORDER BY s.character_key;

--------------------------------------------------------------------------------
-- Heroes: what the event ring proves about each weapon and ability.
--------------------------------------------------------------------------------

-- The catalog. One row per hero and action, read from the game's own code at
-- src/legacy/game.js. message and weapon name the one event the game sends for it.
--
-- message is NULL where the game sends no event of its own. Those rows exist so a
-- page can say so: an action that is missing from the list reads as "nobody used
-- it", and that would be a guess.
--
-- Left out on purpose. KNIGHT_BLOODLUST fires when a stack goes and when it comes,
-- so a count of it counts nothing a reader would recognise. ACTION_BLOCKED names no
-- action. EXPLOSION names no thrower, and the bosses send it too.
CREATE OR REPLACE TABLE dim_hero_action AS
SELECT character_key, action_key, slot_seq, slot, label, message, weapon, note
FROM (VALUES
    ('archer', 'arrow', 1, 'weapon', 'Bow', 'WEAPON_FIRED', 'arrow',
     'A volley from a braced stance is one use.'),
    ('archer', 'pitchfork', 2, 'out of ammo', 'Pitchfork', 'WEAPON_FIRED', 'pitchfork', NULL),
    ('archer', 'dynamite', 3, 'special', 'Dynamite', NULL, NULL,
     'The throw sends no event. An explosion does not say who caused it.'),
    ('archer', 'power_shot', 4, 'shift', 'Power shot', 'ARCHER_POWER_SHOT', NULL, NULL),
    ('archer', 'headshot', 5, 'ultimate', 'Headshot', NULL, NULL,
     'Sends no event of its own. Any ultimate counts it.'),
    ('archer', 'arrow_rain', 5, 'ultimate', 'Arrow rain', 'ARCHER_RAIN', NULL, NULL),
    ('archer', 'any_ultimate', 5, 'ultimate', 'Any ultimate', 'ULTIMATE_FIRED', NULL,
     'Both ultimates of this hero together.'),
    ('archer', 'braced', 6, 'meter', 'Fully braced', 'ARCHER_BRACED', NULL,
     'Times the meter filled, not a key press.'),

    ('wizard', 'bolt', 1, 'weapon', 'Magic bolt', 'WEAPON_FIRED', 'bolt', NULL),
    ('wizard', 'broom', 2, 'out of ammo', 'Broom', 'WEAPON_FIRED', 'broom', NULL),
    ('wizard', 'storm', 3, 'special', 'Lightning storm', 'STORM_CAST', NULL, NULL),
    ('wizard', 'blink', 4, 'shift', 'Blink', 'WIZARD_BLINK', NULL, NULL),
    ('wizard', 'vortex', 5, 'ultimate', 'Vortex', 'WIZARD_VORTEX', NULL, NULL),
    ('wizard', 'beam', 5, 'ultimate', 'The beam', 'WIZARD_BEAM', NULL, NULL),
    ('wizard', 'any_ultimate', 5, 'ultimate', 'Any ultimate', 'ULTIMATE_FIRED', NULL,
     'Both ultimates of this hero together.'),

    ('knight', 'spear', 1, 'weapon', 'Spear', 'WEAPON_FIRED', 'spear', NULL),
    ('knight', 'javelin', 1, 'weapon', 'Javelin', 'WEAPON_FIRED', 'javelin', NULL),
    ('knight', 'whirlwind', 3, 'special', 'Whirlwind', 'WHIRLWIND_START', NULL,
     'Leaves out the fights with the dark knight, who sends the same event.'),
    ('knight', 'shield_charge', 4, 'shift', 'Charge', 'KNIGHT_CHARGE', NULL, NULL),
    ('knight', 'chained_swing', 4, 'shift', 'Swing inside a charge', 'KNIGHT_WHIRL_SWING', NULL, NULL),
    ('knight', 'earthshatter', 5, 'ultimate', 'Earthshatter', 'KNIGHT_EARTHSHATTER', NULL, NULL),
    ('knight', 'leap', 5, 'ultimate', 'The leap', 'KNIGHT_LEAP', NULL, NULL),
    ('knight', 'any_ultimate', 5, 'ultimate', 'Any ultimate', 'ULTIMATE_FIRED', NULL,
     'Both ultimates of this hero together.'),

    ('ranger', 'crossbow', 1, 'weapon', 'Crossbow', 'WEAPON_FIRED', 'crossbow',
     'A volley of bolts is one use. The volleys of full auto are in it.'),
    ('ranger', 'pitchfork', 2, 'out of ammo', 'Pitchfork', 'WEAPON_FIRED', 'pitchfork', NULL),
    ('ranger', 'satchel', 3, 'special', 'Satchel armed', 'SATCHEL_ARMED', NULL,
     'The throw sends no event. This is the second press, which arms it.'),
    ('ranger', 'net', 3, 'special', 'Net', 'WEAPON_FIRED', 'net', NULL),
    ('ranger', 'mark', 4, 'shift', 'Mark', 'RANGER_MARK', NULL, NULL),
    ('ranger', 'harpoon', 5, 'ultimate', 'Harpoon landed', 'RANGER_HARPOON_PULL', NULL,
     'A harpoon that missed sends no event. Any ultimate counts it.'),
    ('ranger', 'full_auto', 5, 'ultimate', 'Full auto', 'RANGER_FULL_AUTO', NULL, NULL),
    ('ranger', 'any_ultimate', 5, 'ultimate', 'Any ultimate', 'ULTIMATE_FIRED', NULL,
     'Both ultimates of this hero together.'),
    ('ranger', 'momentum', 6, 'meter', 'Full momentum', 'RANGER_MOMENTUM', NULL,
     'Times the meter filled, not a key press.'),

    ('sapper', 'charge', 1, 'weapon', 'Bomb', 'WEAPON_FIRED', 'charge', NULL),
    ('sapper', 'pitchfork', 2, 'out of ammo', 'Pitchfork', 'WEAPON_FIRED', 'pitchfork', NULL),
    ('sapper', 'barrage', 3, 'special', 'Barrage', 'WEAPON_FIRED', 'barrage', NULL),
    ('sapper', 'shock_shot', 4, 'shift', 'Shock shot', 'WEAPON_FIRED', 'sapperShot', NULL),
    ('sapper', 'carpet_bomb', 5, 'ultimate', 'Carpet bomb', 'SAPPER_CARPET', NULL, NULL),
    ('sapper', 'big_one', 5, 'ultimate', 'The big one', 'SAPPER_BIG_ONE', NULL, NULL),
    ('sapper', 'any_ultimate', 5, 'ultimate', 'Any ultimate', 'ULTIMATE_FIRED', NULL,
     'Both ultimates of this hero together.')
) AS a (character_key, action_key, slot_seq, slot, label, message, weapon, note);

-- Which weapon each WEAPON_FIRED names. The typed events table does not carry the
-- free data of an event, so this reads the one field out of the record. wire_name
-- keeps a sentence out of it.
CREATE OR REPLACE VIEW fired_weapons AS
WITH drained AS (
    SELECT session_id, page_load_seq, srv AS drained_srv, unnest(events) AS e
    FROM clean WHERE len(events) > 0
)
SELECT session_id, page_load_seq, drained_srv,
       CAST(e.id AS BIGINT)                    AS event_id,
       -- One name per event. A sender that repeats an id gets the first by name.
       min(wire_name(e.data['kind'] ->> '$'))  AS weapon
FROM drained
WHERE is_game_event(e.source) AND e.message = 'WEAPON_FIRED'
GROUP BY session_id, page_load_seq, drained_srv, event_id;

-- One row per hero and action, used or not.
--
-- uses is NULL where the game sends no event, and NULL is not zero. A zero is a
-- claim about the recordings only: an old build may not have sent the event yet.
--
-- A hero gets only his own events. The bosses reuse two of them: a dark knight
-- spins with WHIRLWIND_START, so a wizard who fought him never whirled, and the
-- knight's own spins are not counted while the two fight.
CREATE OR REPLACE VIEW hero_actions AS
WITH performed AS (
    SELECT r.run_id, r.message, r.character_key,
           CASE WHEN r.message = 'WEAPON_FIRED' THEN coalesce(w.weapon, 'not recorded') END AS weapon
    FROM run_events r
    LEFT JOIN fired_weapons w
           ON r.message = 'WEAPON_FIRED'
          AND w.session_id = r.session_id
          AND w.page_load_seq = r.page_load_seq
          AND w.drained_srv = r.drained_srv
          AND w.event_id IS NOT DISTINCT FROM r.event_id
    WHERE r.message IN (SELECT message FROM dim_hero_action)
      AND NOT (r.message = 'WHIRLWIND_START' AND EXISTS (
              SELECT 1 FROM fact_boss_encounter b
              WHERE b.run_id = r.run_id AND b.boss_key = 'dark_knight'
                AND ms_outside(r.arrived_ts, b.started_srv, b.ended_srv)
                    <= page_clock_tolerance_ms()))
),
named AS (
    SELECT p.run_id, p.character_key,
           coalesce(d.action_key, p.weapon) AS action_key,
           d.action_key IS NOT NULL         AS in_catalog
    FROM performed p
    LEFT JOIN dim_hero_action d
           ON d.character_key = p.character_key
          AND d.message = p.message
          AND d.weapon IS NOT DISTINCT FROM p.weapon
    -- A weapon nobody listed stays. Any other event without a row is another
    -- hero's or a boss's.
    WHERE d.action_key IS NOT NULL OR p.message = 'WEAPON_FIRED'
),
counted AS (
    SELECT character_key, action_key, in_catalog,
           count(*)               AS uses,
           count(DISTINCT run_id) AS runs_used
    FROM named GROUP BY character_key, action_key, in_catalog
),
played AS (
    SELECT character_key, count(*) AS runs, sum(sim_active_s) AS sim_active_s
    FROM fact_run GROUP BY character_key
),
listed AS (
    SELECT coalesce(d.character_key, c.character_key) AS character_key,
           coalesce(d.action_key, c.action_key)       AS action_key,
           d.slot, d.slot_seq,
           coalesce(d.label, c.action_key)            AS label,
           d.action_key IS NOT NULL                   AS in_catalog,
           d.action_key IS NULL OR d.message IS NOT NULL AS leaves_event,
           CASE WHEN d.action_key IS NULL THEN 'WEAPON_FIRED ' || c.action_key
                ELSE d.message || coalesce(' ' || d.weapon, '') END AS source_event,
           d.note,
           coalesce(c.uses, 0)      AS uses,
           coalesce(c.runs_used, 0) AS runs_used
    FROM dim_hero_action d
    FULL JOIN counted c
           ON c.character_key = d.character_key AND c.action_key = d.action_key AND c.in_catalog
)
SELECT l.character_key, l.action_key, l.label, l.slot, l.slot_seq, l.in_catalog,
       l.leaves_event, l.source_event,
       CASE WHEN l.leaves_event THEN CAST(l.uses AS INTEGER) END      AS uses,
       CAST(coalesce(p.runs, 0) AS INTEGER)                           AS runs,
       CASE WHEN l.leaves_event THEN CAST(l.runs_used AS INTEGER) END AS runs_used,
       CASE WHEN l.leaves_event
            THEN round(l.uses * 60.0 / nullif(p.sim_active_s, 0), 1) END AS uses_per_min,
       l.note
FROM listed l
LEFT JOIN played p USING (character_key)
ORDER BY l.character_key, l.slot_seq NULLS LAST, l.action_key;
