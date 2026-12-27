-- Gold layer: the game domain, derived from the telemetry.
--
-- Silver answers "is the data sound". Gold answers "what happened in the game".
-- Those are different questions at different grains, which is why this is a
-- separate layer and not more views in 20_curated.sql.
--
-- Three ideas carry this layer.
--
-- 1. A run is not a page load. A page load opens on hello and closes on bye. A
--    run starts when the player enters gameplay and ends when they leave it.
--    One page load holds up to four runs in the fixtures. session_summary has a
--    CTE named `run` that groups by page load, so its `kills` means "the best
--    of up to four runs", not "kills in the run". Gold fixes that grain.
--
-- 2. The reference data decides what a run is, not this file. app_states.csv
--    carries two flags. `in_run` says the state occurs while a run is in
--    progress. `is_run_state` says the simulation clock can advance. They
--    differ: `talents` and `stage_intro` sit inside a run with the clock
--    stopped, so wall time and play time are different numbers and both are
--    published. Play time comes from the clock itself, see run_pulse. A
--    state the file does not list is placed by its clock and its neighbours,
--    see run_pulse, and unknown_values names it.
--
-- 3. A boss defeat is an event, not a guess. The game emits BOSS_DEATH_START
--    when a boss falls, and fact_boss_encounter gives each one to one fight. The
--    state that followed the fight travels beside it as next_state, and it
--    decides only whether an undefeated fight ended in a death.
--
-- Slowly changing dimensions. Two kinds live here, and the split is deliberate.
--
-- A dimension whose value decided something keeps its history. A quarantine
-- decision taken under events_per_beat = 400 cannot be reproduced once that
-- number moves, and a run labelled "archer, fast glass cannon" cannot be read
-- back once the playbook rewrites that line. The flags of a state decide what is
-- play and what is a pause, so reclassifying a state would rewrite every past
-- run. Those are Type 2.
--
-- modes have no dimension table. Nothing published names a mode, and ref_modes
-- already serves the contract check.
--
-- valid_from here is valid time: when the value became true in its own source,
-- declared in the file that holds it. A member dates from the first crow-archer
-- commit that names it, and a cap from the commit that put it in the contract.
-- Every member predates every fact, so a fact can join the version in force at
-- its own timestamp. The dates live in committed files, so a rebuild from
-- nothing produces the same history.
--
-- An experiment, see ROADMAP.md. No reference row and no cap has a valid_to
-- yet, so every history below holds one version per member.

--------------------------------------------------------------------------------
-- dim_app_state. Type 2, and the one dimension a fact joins as-of.
--
-- is_run_state decides something, so it is not a description. run_replay draws
-- play and pause from it, and run_pulse counts play time from it when a pulse has
-- no clock. run_pulse joins the version in force when each pulse arrived, so a
-- state reclassified from a later date changes the runs after that date and
-- leaves every earlier run as it was.
--------------------------------------------------------------------------------
CREATE OR REPLACE TABLE dim_app_state AS
SELECT state AS state_key,
       is_run_state,
       in_run,
       note AS description,
       CAST(row_number() OVER (PARTITION BY state ORDER BY valid_from) AS INTEGER)
            AS version_seq,
       valid_from,
       valid_to,
       valid_to IS NULL AS is_current
FROM ref_state_versions;

-- Its own file rather than rows in reference_history, because a state carries
-- two flags and a member carries a description. Folding them together would
-- hide a change to a flag behind an unchanged description.
CREATE OR REPLACE VIEW app_state_history AS
SELECT state_key,
       version_seq,
       is_run_state,
       in_run,
       description,
       valid_from,
       valid_to,
       is_current,
       CASE WHEN is_current THEN 'in force' ELSE 'superseded' END AS status
FROM dim_app_state
ORDER BY state_key, version_seq;

--------------------------------------------------------------------------------
-- dim_member. Type 2, every versioned reference member in one table.
--
-- Characters, bosses and maps have the same shape, a key and a description, so
-- they share one table and the dimension name is a column. Nothing downstream reads
-- this table: each dimension keeps its own table below, so a join stays a join
-- against dim_character rather than a filter a caller has to remember.
--
-- The reference files declare every version with its dates, so this is a plain
-- rebuild. No pass compares the file to what an earlier run stored, and
-- deleting flightdeck.duckdb loses nothing.
--------------------------------------------------------------------------------
CREATE OR REPLACE VIEW ref_members AS
SELECT 'character' AS dimension, "char" AS member_key, note AS description, valid_from, valid_to
FROM ref_char_versions
UNION ALL
SELECT 'boss', boss, note, valid_from, valid_to FROM ref_boss_versions
UNION ALL
SELECT 'map', "map", note, valid_from, valid_to FROM ref_map_versions;

CREATE OR REPLACE TABLE dim_member AS
SELECT dimension,
       member_key,
       description,
       CAST(row_number() OVER (PARTITION BY dimension, member_key ORDER BY valid_from)
            AS INTEGER) AS version_seq,
       valid_from,
       valid_to,
       valid_to IS NULL AS is_current
FROM ref_members;

-- The current version of each dimension, with the columns every consumer here
-- already reads. The version columns are deliberately absent: a join that wants
-- one row per character must not have to filter for it.
CREATE OR REPLACE TABLE dim_character AS
SELECT member_key AS character_key, description
FROM dim_member WHERE dimension = 'character' AND is_current;

CREATE OR REPLACE TABLE dim_boss AS
SELECT member_key AS boss_key, description
FROM dim_member WHERE dimension = 'boss' AND is_current;

CREATE OR REPLACE TABLE dim_map AS
SELECT member_key AS map_key, description
FROM dim_member WHERE dimension = 'map' AND is_current;

-- One change log across the three dimensions, published as one file. A reader asking
-- "what did the playbook say about archer before" reads this and nothing else.
CREATE OR REPLACE VIEW reference_history AS
SELECT dimension,
       member_key,
       version_seq,
       description,
       valid_from,
       valid_to,
       is_current,
       CASE WHEN is_current THEN 'in force' ELSE 'superseded' END AS status
FROM dim_member
ORDER BY dimension, member_key, version_seq;

--------------------------------------------------------------------------------
-- dim_contract_cap. Type 2, on its own, for one reason.
--
-- A cap is a number and a member is a description, so folding the cap into
-- dim_member would mean storing 400 as text. The versions come from
-- contract_caps, which 10_typed.sql fills from the contract.
--
-- The history matters because the cap decided something. A record moved to
-- quarantine because a cap said so, and the old value has to survive the change
-- for that decision to stay explainable.
--------------------------------------------------------------------------------
CREATE OR REPLACE TABLE dim_contract_cap AS
SELECT name  AS cap_key,
       value AS cap_value,
       CAST(row_number() OVER (PARTITION BY name ORDER BY valid_from) AS INTEGER)
             AS version_seq,
       valid_from,
       valid_to,
       valid_to IS NULL AS is_current
FROM contract_caps;

CREATE OR REPLACE VIEW contract_cap_history AS
SELECT cap_key,
       cap_value,
       valid_from,
       valid_to,
       is_current,
       CASE WHEN is_current THEN 'in force' ELSE 'superseded' END AS status
FROM dim_contract_cap
ORDER BY cap_key, valid_from;

-- reference_governance. One row per versioned dimension, plus a total row.
--
-- A page may select and format but may not aggregate, so the totals live here. GROUPING SETS gives the per
-- dimension rows and the total from one scan, which keeps the two from ever
-- disagreeing.
CREATE OR REPLACE VIEW reference_governance AS
WITH versioned AS (
    SELECT dimension, member_key, version_seq, valid_from, is_current
    FROM dim_member
    UNION ALL
    SELECT 'app state', state_key, version_seq, valid_from, is_current
    FROM dim_app_state
    UNION ALL
    SELECT 'contract cap', cap_key, version_seq, valid_from, is_current
    FROM dim_contract_cap
),
rolled AS (
    SELECT dimension,
           CAST(grouping(dimension) AS INTEGER)                 AS is_total,
           CAST(count(DISTINCT member_key) AS INTEGER)          AS members,
           CAST(count(DISTINCT member_key) FILTER (WHERE is_current) AS INTEGER)
                                                                AS members_in_force,
           CAST(count(*) AS INTEGER)                            AS versions,
           CAST(count(*) FILTER (WHERE NOT is_current) AS INTEGER) AS superseded,
           max(version_seq)                                     AS deepest_history,
           min(valid_from)                                      AS first_valid_from,
           max(valid_from)                                      AS last_change
    FROM versioned
    GROUP BY GROUPING SETS ((dimension), ())
)
SELECT coalesce(dimension, 'every dimension') AS dimension,
       members,
       members_in_force,
       versions,
       superseded,
       deepest_history,
       first_valid_from,
       last_change
FROM rolled
ORDER BY is_total, dimension;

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
    message = 'Uncaught Error: flight-recorder self-test';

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
       i.incident = 'error' AND coalesce(is_self_test(i.what), false)  AS self_test,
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
