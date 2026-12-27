-- Gold layer, part 2 of 4: page loads, runs, boss fights and stages, at their own grain.
-- 21_gold_dimensions.sql says what this layer is for.

--------------------------------------------------------------------------------
-- page_load_build. Which game version each page load ran, one row per page load.
--
-- The recorder names its build in the hello. A recording made before that field
-- existed has none, and it says so in words, because a NULL on a chart reads as a
-- fault in the chart. A page load whose hello never arrived is a third case.
--
-- One row per page load, whatever was posted. sessions holds one row per hello,
-- and a sender can post two, so a count over sessions would double.
--
-- build_seq is the order the versions first arrived in. A version has no other
-- order: the part after the + is a commit.
--------------------------------------------------------------------------------
CREATE OR REPLACE MACRO names_a_version(build) AS
    build NOT IN ('before versions', 'no hello record', 'withheld');

CREATE OR REPLACE TABLE page_load_build AS
WITH opened AS (
    SELECT session_id, page_load_seq, min(srv) AS first_srv, max(srv) AS last_srv
    FROM clean GROUP BY session_id, page_load_seq
),
said_hello AS (
    SELECT session_id, page_load_seq,
           coalesce(arg_min(build, hello_srv), 'before versions') AS build
    FROM sessions GROUP BY session_id, page_load_seq
),
named AS (
    SELECT o.session_id, o.page_load_seq, o.first_srv, o.last_srv,
           coalesce(h.build, 'no hello record') AS build
    FROM opened o
    LEFT JOIN said_hello h USING (session_id, page_load_seq)
),
dated AS (
    SELECT *, min(first_srv) OVER (PARTITION BY build) AS build_first_srv
    FROM named
)
SELECT session_id, page_load_seq, build,
       CAST(dense_rank() OVER (ORDER BY build_first_srv, build) AS INTEGER) AS build_seq,
       first_srv, last_srv
FROM dated;

--------------------------------------------------------------------------------
-- Run segmentation. One home for the window logic, because both facts need it.
--
-- run_seq counts run starts within a page load. A run starts on the first
-- in_run state after a state that was not in_run, which is exactly the
-- charselect -> playing and menu -> playing transitions the fixtures show.
--
-- The cast to INTEGER is not cosmetic. A window sum returns HUGEINT, and a
-- HUGEINT lands as DOUBLE in Parquet, so every consumer downstream would have
-- to cast it back.
--
-- Two times per pulse, both up to the next pulse of the same page load. held_s is
-- the wall time. played_s is what the simulation clock of the game gained. In a
-- background tab the game stops its clock and the state stays `playing`, so the
-- state alone would count minutes in which nobody played. Every play time in this
-- layer sums played_s.
--------------------------------------------------------------------------------
CREATE OR REPLACE TABLE run_pulse AS
WITH known AS (
    SELECT p.*,
           d.in_run,
           d.is_run_state,
           -- The clock moved while the page stayed in this state. A step across a
           -- change of state proves nothing, because the state before it may have
           -- moved the clock.
           lag(p.state) OVER w = p.state AND p.t > lag(p.t) OVER w AS clock_moved
    FROM pulses p
    -- The version in force when the pulse arrived. LEFT, because a state the
    -- contract does not know has no version, and its pulses must not vanish.
    LEFT JOIN dim_app_state d
      ON d.state_key = p.state
     AND srv_time(p.srv) >= d.valid_from
     AND srv_time(p.srv) <  coalesce(d.valid_to, 'infinity'::TIMESTAMPTZ)
    WINDOW w AS (PARTITION BY p.session_id, p.page_load_seq ORDER BY p.srv, p.record_id)
),
-- An unknown state in which the simulation clock runs is play, in a run and
-- advancing. That is what is_run_state says about a known one.
inferred AS (
    SELECT state, coalesce(bool_or(clock_moved), false) AS clock_runs
    FROM known WHERE in_run IS NULL GROUP BY state
),
placed AS (
    SELECT k.* EXCLUDE (in_run, is_run_state, clock_moved),
           -- The pause menu opens the controls screen and gets it back, and so does the
           -- title screen. So the state before it says whether it is in a run.
           CASE WHEN k.state IS DISTINCT FROM 'controls'
                THEN coalesce(k.in_run, CASE WHEN i.clock_runs THEN true END) END AS in_run,
           coalesce(k.is_run_state, i.clock_runs, false)            AS is_run_state
    FROM known k
    LEFT JOIN inferred i ON k.in_run IS NULL AND i.state IS NOT DISTINCT FROM k.state
),
-- An unknown state with a still clock is a screen. It belongs to a run when the
-- state before it did, and so does the controls screen. An overlay does not cut one
-- run into two.
settled AS (
    SELECT * REPLACE (coalesce(in_run, last_value(in_run IGNORE NULLS) OVER (
                          PARTITION BY session_id, page_load_seq ORDER BY srv, record_id
                          ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW), false) AS in_run)
    FROM placed
),
labelled AS (
    SELECT p.session_id,
           p.page_load_seq,
           p.client_id,
           p.srv,
           p.record_id,
           p.state,
           p."char"                                       AS character_key,
           p.mode                                         AS mode_key,
           p.map,
           p.boss                                         AS boss_key,
           p.kills,
           p.hp,
           p.in_run,
           p.is_run_state,
           lag(p.in_run) OVER w                           AS prev_in_run,
           -- The wall time this pulse covers, measured to the next pulse in the
           -- same page load. The last pulse of a page load covers nothing.
           coalesce(lead(p.srv) OVER w - p.srv, 0) / 1000.0 AS held_s,
           lead(p.t) OVER w - p.t                         AS clock_gained_s
    FROM settled p
    WINDOW w AS (PARTITION BY p.session_id, p.page_load_seq ORDER BY p.srv, p.record_id)
),
numbered AS (
    SELECT *,
           CAST(sum(CASE WHEN in_run AND (prev_in_run IS NULL OR NOT prev_in_run)
                         THEN 1 ELSE 0 END)
               OVER (PARTITION BY session_id, page_load_seq
                     ORDER BY srv, record_id ROWS UNBOUNDED PRECEDING) AS INTEGER) AS run_seq
    FROM labelled
)
SELECT session_id || '#' || page_load_seq || '/' || run_seq AS run_id,
       session_id, page_load_seq, run_seq, client_id, srv, state,
       character_key, mode_key, map, boss_key,
       -- The HUD counter, less the kills a retry of the crow king opens with. The
       -- game puts it back to the ten that called him, and they belong to the run
       -- before. Only a retry opens a run on his entrance.
       kills - CASE WHEN first_value(state) OVER opening = 'boss_entrance'
                    THEN first_value(kills) OVER opening ELSE 0 END AS kills,
       hp, in_run, is_run_state, held_s,
       -- A new run puts the clock back, which is no play time. The clock cannot
       -- outrun the wall time by more than the second between two beats. A pulse
       -- without a clock falls back to what its state says.
       CAST(CASE WHEN clock_gained_s IS NOT NULL
                 THEN least(greatest(clock_gained_s, 0), held_s + 1)
                 WHEN is_run_state THEN held_s
                 ELSE 0 END AS DOUBLE) AS played_s
FROM numbered
WHERE in_run AND run_seq >= 1
WINDOW opening AS (PARTITION BY session_id, page_load_seq, run_seq ORDER BY srv, record_id);

--------------------------------------------------------------------------------
-- run_events. The game events in the ring, placed inside the run they belong to.
--
-- pulses carry srv, the server clock. The event ring carries only the page
-- clock, so the join reads arrived_ts, which 10_typed.sql moves to the server
-- clock. What is left is the beat: an event waits up to a second in the ring, so
-- the last kills of a run arrive after its last pulse. A 1.5 s tolerance either
-- side of the run's srv bounds covers that and a slow request. ts stays on the
-- page clock, because the gap between two kills is the page's to measure.
--
-- The tolerance alone is not enough. A player who restarts at once opens a run
-- about a second after the last one, and the window then reaches both. So each
-- event goes to one run, the nearest, and to the earlier one on a tie.
--
-- This sits above fact_run rather than with the other event views below,
-- because fact_run counts kill events and cannot read a relation defined after
-- it. One bridge, one home: every relation that places an event in a run reads it
-- rather than repeating the join.
--------------------------------------------------------------------------------
CREATE OR REPLACE MACRO page_clock_tolerance_ms() AS 1500;

-- How far a moment sits outside a span of time, both on the server clock. 0 inside it,
-- NULL for an event that names no moment, which a join on it then leaves out.
CREATE OR REPLACE MACRO ms_outside(ts, first_srv, last_srv) AS
    CASE WHEN ts IS NOT NULL THEN greatest(first_srv - ts, ts - last_srv, 0) END;

CREATE OR REPLACE VIEW run_events AS
WITH runs AS (
    SELECT run_id, session_id, page_load_seq,
           -- The same name as in fact_run, so a join of the two finds a run without one.
           coalesce(arg_min(character_key, srv), 'not recorded') AS character_key,
           min(srv) AS s0, max(srv) AS s1
    FROM run_pulse
    GROUP BY run_id, session_id, page_load_seq
)
SELECT r.run_id, r.character_key, e.message, e."timestamp" AS ts, e.arrived_ts,
       e.session_id, e.page_load_seq, e.drained_srv, e.id AS event_id
FROM events e
JOIN runs r ON e.session_id = r.session_id
           AND e.page_load_seq = r.page_load_seq
           AND ms_outside(e.arrived_ts, r.s0, r.s1) <= page_clock_tolerance_ms()
WHERE is_game_event(e.source)
-- events is a table, so its rowid names one event.
QUALIFY row_number() OVER (PARTITION BY e.rowid
                           ORDER BY ms_outside(e.arrived_ts, r.s0, r.s1), r.s0) = 1;

-- The kill events alone. Every event-grain view below stands on this. The game
-- sends one event type per kind of victim, and this is where the three meet.
--
-- ts is the page clock, for the gap between two kills. arrived_ts is the server
-- clock, for the place of a kill in its run. The two never share an axis.
CREATE OR REPLACE VIEW run_kill_events AS
WITH named AS (
    SELECT run_id, character_key, message, ts, arrived_ts,
           CASE message WHEN 'CROW_KILLED'     THEN 'crow'
                        WHEN 'SKELETON_KILLED' THEN 'skeleton'
                        WHEN 'SOLDIER_KILLED'  THEN 'soldier' END AS victim
    FROM run_events
)
SELECT run_id, character_key, message, victim, ts, arrived_ts
FROM named WHERE victim IS NOT NULL;

-- A boss is on the map from his entrance, or in ordinary play. The minotaur hunts
-- the player through the maze and a siege sends a boss into a wave, both without an
-- entrance. On any other screen the game only names the boss that comes next.
CREATE OR REPLACE MACRO boss_on_map(state, is_run_state) AS
    state = 'boss_entrance' OR is_run_state;

--------------------------------------------------------------------------------
-- fact_run. One row per run.
--
-- kills is max(), not max() - min(), because the counter resets to zero when a
-- run starts from the menu. run_pulse has already taken off what a retry opens
-- with. A kill in the second of the death arrives on the gameover beat, which is
-- not part of the run, so closing_kills adds what the counter gained there.
--------------------------------------------------------------------------------
CREATE OR REPLACE TABLE fact_run AS
WITH bounds AS (
    SELECT run_id, any_value(session_id) AS session_id,
           any_value(page_load_seq) AS page_load_seq, max(srv) AS last_srv
    FROM run_pulse GROUP BY run_id
),
ended AS (
    -- The first state after the run, which is how a run reports its ending, and
    -- the kills the counter gained on that beat. A reset counter gains nothing.
    SELECT b.run_id,
           arg_min(p.state, p.srv) FILTER (WHERE p.srv > b.last_srv) AS ended_on,
           greatest(arg_min(p.kills, p.srv) FILTER (WHERE p.srv > b.last_srv)
                    - arg_max(p.kills, p.srv) FILTER (WHERE p.srv <= b.last_srv), 0)
               AS closing_kills
    FROM bounds b
    JOIN pulses p ON p.session_id = b.session_id AND p.page_load_seq = b.page_load_seq
    GROUP BY b.run_id
),
counted AS (
    SELECT run_id,
           count(*) FILTER (WHERE victim = 'crow')     AS crow_kills,
           count(*) FILTER (WHERE victim = 'skeleton') AS skeleton_kills,
           count(*) FILTER (WHERE victim = 'soldier')  AS soldier_kills,
           count(*)                                    AS kill_events
    FROM run_kill_events GROUP BY run_id
)
SELECT r.run_id,
       r.session_id,
       r.page_load_seq,
       r.run_seq,
       r.client_id,
       -- The character and mode a run opens with. Both are stable for the whole
       -- run in the fixtures, and a test pins that. arg_min is deterministic
       -- where any_value is not, so a re-run cannot quietly pick differently.
       coalesce(arg_min(r.character_key, r.srv), 'not recorded') AS character_key,
       arg_min(r.mode_key, r.srv)                              AS mode_key,
       -- map is NOT a run attribute. One fixture run walks castle, maze and
       -- forest as it progresses stages, so a single map column would report
       -- whichever row won a race. The grain below a run is a stage, and
       -- fact_stage holds it, so a run reports its span of maps instead.
       count(DISTINCT r.map)                                   AS maps_visited,
       arg_min(r.map, r.srv)                                   AS first_map,
       arg_max(r.map, r.srv)                                   AS last_map,
       min(r.srv)                                              AS started_srv,
       max(r.srv)                                              AS ended_srv,
       round((max(r.srv) - min(r.srv)) / 1000.0, 1)            AS duration_s,
       round(sum(r.played_s), 1)                               AS sim_active_s,
       -- kills is the HUD counter, which the game writes onto every pulse. It
       -- counts crows only: the game keeps skeletons and soldiers in counters it
       -- does not send. So crow_kills is the same fact from the event ring, and
       -- kill_reconciliation compares those two. kill_events is every kill, the
       -- sum of the three kinds.
       max(r.kills) + coalesce(any_value(e.closing_kills), 0)  AS kills,
       CAST(coalesce(any_value(c.crow_kills), 0) AS INTEGER)     AS crow_kills,
       CAST(coalesce(any_value(c.skeleton_kills), 0) AS INTEGER) AS skeleton_kills,
       CAST(coalesce(any_value(c.soldier_kills), 0) AS INTEGER)  AS soldier_kills,
       CAST(coalesce(any_value(c.kill_events), 0) AS INTEGER)  AS kill_events,
       arg_min(r.hp, r.srv)                                    AS hp_first,
       min(r.hp)                                               AS hp_min,
       arg_max(r.hp, r.srv)                                    AS hp_last,
       count(DISTINCT r.state)                                 AS states_visited,
       count(DISTINCT r.boss_key)
           FILTER (WHERE boss_on_map(r.state, r.is_run_state)) AS bosses_faced,
       coalesce(any_value(e.ended_on), 'no further state')     AS ended_on,
       CASE coalesce(any_value(e.ended_on), 'none')
           WHEN 'gameover'   THEN 'died'
           WHEN 'win'        THEN 'won'
           WHEN 'menu'       THEN 'left to menu'
           WHEN 'charselect' THEN 'left to menu'
           WHEN 'mapselect'  THEN 'left to menu'
           ELSE 'unresolved, page load ended first'
       END                                                     AS outcome
FROM run_pulse r
LEFT JOIN ended e USING (run_id)
LEFT JOIN counted c USING (run_id)
GROUP BY r.run_id, r.session_id, r.page_load_seq, r.run_seq, r.client_id;

--------------------------------------------------------------------------------
-- fact_boss_encounter. One row per contiguous block of pulses naming a boss, from
-- the first one with the boss on the map. A block without such a pulse is no fight.
--
-- A pulse with no boss ends the block. A siege can send the same boss twice, and
-- the beats between the two waves are what tells the fights apart.
--
-- outcome has three values, decided in this order.
--   defeated    a BOSS_DEATH_START event belongs to the fight. The player can
--               still die in the second that follows, and the boss is down.
--   died        no such event, and the next state is gameover.
--   unresolved  neither. The player left, the page closed, or the player got
--               past a boss without a defeat.
--------------------------------------------------------------------------------
CREATE OR REPLACE TABLE fact_boss_encounter AS
WITH boss_pulses AS (
    SELECT *,
           lag(boss_key) OVER (PARTITION BY run_id ORDER BY srv) AS prev_boss
    FROM run_pulse
),
named AS (
    SELECT *,
           sum(CASE WHEN prev_boss IS DISTINCT FROM boss_key THEN 1 ELSE 0 END)
               OVER (PARTITION BY run_id ORDER BY srv ROWS UNBOUNDED PRECEDING) AS block_seq
    FROM boss_pulses
    WHERE boss_key IS NOT NULL
),
fought AS (
    SELECT * FROM named
    QUALIFY srv >= min(srv) FILTER (WHERE boss_on_map(state, is_run_state))
                       OVER (PARTITION BY run_id, block_seq)
),
blocked AS (
    SELECT *,
           CAST(dense_rank() OVER (PARTITION BY run_id ORDER BY block_seq) AS INTEGER)
               AS encounter_seq
    FROM fought
),
bounds AS (
    SELECT run_id, encounter_seq,
           any_value(session_id)                        AS session_id,
           any_value(page_load_seq)                     AS page_load_seq,
           any_value(boss_key)                          AS boss_key,
           arg_min(character_key, srv)                  AS character_key,
           min(srv)                                     AS started_srv,
           max(srv)                                     AS ended_srv,
           round((max(srv) - min(srv)) / 1000.0, 1)     AS duration_s,
           round(sum(played_s), 1)                      AS sim_active_s,
           max(kills) - min(kills)                      AS kills_during,
           min(hp)                                      AS hp_min
    FROM blocked GROUP BY run_id, encounter_seq
),
-- Each death event goes to one fight. The match uses the tolerance run_events
-- documents, and it can reach two fights when one follows the other. A death ends a
-- fight, so a fight that had started at that moment comes before one that had
-- not. The nearest of those wins, and the earlier one on a tie.
deaths AS (
    SELECT b.run_id, b.encounter_seq, e.arrived_ts
    FROM events e
    JOIN bounds b ON b.session_id = e.session_id
                 AND b.page_load_seq = e.page_load_seq
                 AND ms_outside(e.arrived_ts, b.started_srv, b.ended_srv)
                     <= page_clock_tolerance_ms()
    WHERE is_game_event(e.source) AND e.message = 'BOSS_DEATH_START'
    QUALIFY row_number() OVER (
        PARTITION BY e.rowid
        ORDER BY b.started_srv > e.arrived_ts,
                 ms_outside(e.arrived_ts, b.started_srv, b.ended_srv),
                 b.started_srv) = 1
),
fell AS (
    SELECT run_id, encounter_seq, min(arrived_ts) AS defeated_srv
    FROM deaths GROUP BY run_id, encounter_seq
),
followed AS (
    SELECT b.*,
           f.defeated_srv,
           f.run_id IS NOT NULL AS defeated,
           (SELECT arg_min(p.state, p.srv)
            FROM pulses p
            WHERE p.session_id = b.session_id
              AND p.page_load_seq = b.page_load_seq
              AND p.srv > b.ended_srv) AS next_state
    FROM bounds b
    LEFT JOIN fell f USING (run_id, encounter_seq)
)
SELECT w.run_id || '/b' || w.encounter_seq AS encounter_id,
       w.run_id, w.session_id, w.page_load_seq, w.boss_key, w.character_key,
       w.started_srv, w.ended_srv, w.duration_s, w.sim_active_s,
       -- From the HUD counter on the pulses, so crows only.
       w.kills_during, w.hp_min,
       coalesce(w.next_state, 'no further state') AS next_state,
       w.defeated,
       CASE
           WHEN w.defeated                THEN 'defeated'
           WHEN w.next_state = 'gameover' THEN 'died'
           ELSE 'unresolved'
       END AS outcome,
       -- The moment the boss fell, on the server clock. NULL when he did not.
       w.defeated_srv,
       -- The same counter over the whole run, and the part of it this fight holds.
       -- A castle fight kills skeletons, so its share reads 0 and that is right.
       r.kills AS run_kills,
       round(100.0 * w.kills_during / nullif(r.kills, 0), 1) AS run_kills_pct
FROM followed w
JOIN fact_run r USING (run_id);

--------------------------------------------------------------------------------
-- fact_stage. One row per run and stretch on one map.
--
-- A stage ends where the next one starts, so the stages of a run cover it with no
-- hole and sum to it: duration_s, sim_active_s and the kills all add up to
-- fact_run. A run that comes back to a map has a second stage there.
--
-- In a brawl a new map is progress: forest, castle, maze, bastion. In waves the
-- player picks the map, so the first stage is a choice and says nothing about how
-- far the run got. stage_progress keeps the modes apart for that reason.
--
-- A kill belongs to the stage the run was on when it happened, by arrived_ts. The
-- map changes with the clock stopped, so no kill falls in the second between the
-- change and the beat that reports it.
--------------------------------------------------------------------------------
CREATE OR REPLACE TABLE fact_stage AS
WITH stepped AS (
    SELECT run_id, session_id, page_load_seq, character_key, map, srv, played_s,
           CASE WHEN row_number() OVER w = 1 OR map IS DISTINCT FROM lag(map) OVER w
                THEN 1 ELSE 0 END AS opens
    FROM run_pulse
    WINDOW w AS (PARTITION BY run_id ORDER BY srv)
),
numbered AS (
    SELECT *,
           CAST(sum(opens) OVER (PARTITION BY run_id ORDER BY srv ROWS UNBOUNDED PRECEDING)
                AS INTEGER) AS stage_seq
    FROM stepped
),
stretches AS (
    SELECT run_id, stage_seq,
           any_value(session_id)       AS session_id,
           any_value(page_load_seq)    AS page_load_seq,
           any_value(map)              AS map_key,
           arg_min(character_key, srv) AS character_key,
           min(srv)                    AS started_srv,
           max(srv)                    AS last_srv,
           sum(played_s)               AS sim_active_s
    FROM numbered GROUP BY run_id, stage_seq
),
-- takes_from and takes_until reach past the run on both sides, because the first
-- and the last events of a run arrive outside its beats.
bounded AS (
    SELECT s.*,
           lead(started_srv) OVER w AS next_srv,
           CASE WHEN stage_seq = 1 THEN 0 ELSE started_srv END AS takes_from,
           coalesce(lead(started_srv) OVER w, 9223372036854775807) AS takes_until
    FROM stretches s
    WINDOW w AS (PARTITION BY run_id ORDER BY stage_seq)
),
killed AS (
    SELECT b.run_id, b.stage_seq,
           count(*) FILTER (WHERE k.victim = 'crow')     AS crow_kills,
           count(*) FILTER (WHERE k.victim = 'skeleton') AS skeleton_kills,
           count(*) FILTER (WHERE k.victim = 'soldier')  AS soldier_kills,
           count(*)                                      AS kill_events
    FROM bounded b
    JOIN run_kill_events k ON k.run_id = b.run_id
                          AND k.arrived_ts >= b.takes_from AND k.arrived_ts < b.takes_until
    GROUP BY b.run_id, b.stage_seq
),
fought AS (
    SELECT b.run_id, b.stage_seq,
           count(*)                            AS bosses_met,
           count(*) FILTER (WHERE e.defeated)  AS bosses_defeated
    FROM bounded b
    JOIN fact_boss_encounter e ON e.run_id = b.run_id
                              AND e.started_srv >= b.takes_from AND e.started_srv < b.takes_until
    GROUP BY b.run_id, b.stage_seq
)
SELECT b.run_id || '/s' || b.stage_seq                   AS stage_id,
       b.run_id, b.session_id, b.page_load_seq, b.stage_seq,
       r.mode_key,
       b.map_key,
       b.character_key,
       b.started_srv,
       coalesce(b.next_srv, b.last_srv)                  AS ended_srv,
       round((coalesce(b.next_srv, b.last_srv) - b.started_srv) / 1000.0, 1) AS duration_s,
       round(b.sim_active_s, 1)                          AS sim_active_s,
       CAST(coalesce(k.crow_kills, 0) AS INTEGER)        AS crow_kills,
       CAST(coalesce(k.skeleton_kills, 0) AS INTEGER)    AS skeleton_kills,
       CAST(coalesce(k.soldier_kills, 0) AS INTEGER)     AS soldier_kills,
       CAST(coalesce(k.kill_events, 0) AS INTEGER)       AS kill_events,
       CAST(coalesce(f.bosses_met, 0) AS INTEGER)        AS bosses_met,
       CAST(coalesce(f.bosses_defeated, 0) AS INTEGER)   AS bosses_defeated,
       CASE WHEN b.next_srv IS NOT NULL THEN 'moved on' ELSE r.outcome END AS ended
FROM bounded b
JOIN fact_run r USING (run_id)
LEFT JOIN killed k USING (run_id, stage_seq)
LEFT JOIN fought f USING (run_id, stage_seq);
