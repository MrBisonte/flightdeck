-- Gold layer: the game domain, derived from the telemetry.
--
-- Four files build it, in the order of their numbers:
--   21_gold_dimensions.sql   the reference data, with its history
--   22_gold_facts.sql        page loads, runs, boss fights and stages
--   23_gold_metrics.sql      the numbers per hero, boss, map and run
--   24_gold_pages.sql        the replay, the balance per game version, home_facts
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
