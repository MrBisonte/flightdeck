-- Typed layer: the relational model the playbook documents, plus the contract.
--
-- Two ideas carry this layer.
--
-- 1. A session file is not always a page load. The first sink wrote one file per
--    server process, and one such file holds every page load that happened
--    during it. The fixtures hold 17 hello records across 4 files. Event ids
--    restart at 1 on every page load, so the file name cannot key anything. The
--    current sink writes one file per page load, and both kinds load. client_id is
--    the page load's identity, from the recorder's own cid; page_load_seq ranks
--    those clients by when each one first arrived.
--
-- 2. Nothing is dropped. A row that violates the contract is written to
--    quarantine with a reason and excluded from the clean relations, so the
--    counts always reconcile: clean + quarantined = landed.

CREATE OR REPLACE VIEW raw AS
SELECT * FROM read_parquet('warehouse/raw/**/*.parquet', hive_partitioning = true);

-- Reference dimensions, the second source. Documented domain, not observed values.
CREATE OR REPLACE VIEW ref_modes  AS SELECT * FROM read_csv('fixtures/reference/modes.csv');
-- app_states.csv, characters.csv, boss_kinds.csv and maps.csv hold one row per
-- version, each with the dates it was valid in the game. The _versions views
-- carry every row for 22_gold.sql. ref_states, ref_chars, ref_bosses and ref_maps
-- keep the shape every check here reads: one row per member, its version still
-- in force.
CREATE OR REPLACE VIEW ref_state_versions AS
SELECT * FROM read_csv('fixtures/reference/app_states.csv',
                       types = {'valid_from': 'TIMESTAMPTZ', 'valid_to': 'TIMESTAMPTZ'});
CREATE OR REPLACE VIEW ref_char_versions AS
SELECT * FROM read_csv('fixtures/reference/characters.csv',
                       types = {'valid_from': 'TIMESTAMPTZ', 'valid_to': 'TIMESTAMPTZ'});
CREATE OR REPLACE VIEW ref_boss_versions AS
SELECT * FROM read_csv('fixtures/reference/boss_kinds.csv',
                       types = {'valid_from': 'TIMESTAMPTZ', 'valid_to': 'TIMESTAMPTZ'});
CREATE OR REPLACE VIEW ref_map_versions AS
SELECT * FROM read_csv('fixtures/reference/maps.csv',
                       types = {'valid_from': 'TIMESTAMPTZ', 'valid_to': 'TIMESTAMPTZ'});
CREATE OR REPLACE VIEW ref_states AS
SELECT state, is_run_state, in_run, note FROM ref_state_versions WHERE valid_to IS NULL;
CREATE OR REPLACE VIEW ref_chars  AS SELECT "char", note FROM ref_char_versions WHERE valid_to IS NULL;
CREATE OR REPLACE VIEW ref_bosses AS SELECT boss, note   FROM ref_boss_versions WHERE valid_to IS NULL;
CREATE OR REPLACE VIEW ref_maps   AS SELECT "map", note  FROM ref_map_versions  WHERE valid_to IS NULL;
-- The two lists with no description of their own come straight from the game's
-- generated schema, so neither has a second copy here to fall behind.
CREATE OR REPLACE VIEW ref_alarm_classes AS
SELECT unnest(enums.alarm_class) AS class FROM read_json('contracts/game_schema.json');
CREATE OR REPLACE VIEW ref_events AS
SELECT unnest(enums.event) AS event FROM read_json('contracts/game_schema.json');
-- The known request origins. Not from the playbook: this one describes where
-- the game runs, so scripts/sanitize_flightlog.py reads the same file.
CREATE OR REPLACE VIEW ref_origins AS SELECT * FROM read_csv('fixtures/reference/origins.csv');

-- The origin of a page load, from the href the recorder already sends. The
-- wire format carries no origin field, and a parallel change to the game is
-- not adding one, so it is derived here instead of expected on the wire.
-- coalesce, so a missing href reads as the empty string and fails the join
-- rather than disappearing into a NULL comparison.
CREATE OR REPLACE MACRO origin_of(href) AS
    coalesce(regexp_extract(href, '^(https?://[^/]+)', 1), '');

-- Contract caps, materialized as a table rather than session variables.
--
-- Session variables do not survive across connections, so a later layer opening
-- its own connection would silently read NULL and every cap check would pass.
-- As a table the contract is durable, queryable, and joinable, which is what
-- governance as code should mean in practice.
--
-- Mirrored from contracts/flight_log.yml, which is the source of truth.
-- tests/test_contract.py asserts these agree.
--
-- One row per value a cap has held, with the dates the contract declared it.
-- cap() reads the value still in force. 22_gold.sql keeps the rest as history.
CREATE OR REPLACE TABLE contract_caps (
    name       VARCHAR,
    value      BIGINT,
    valid_from TIMESTAMP WITH TIME ZONE,
    valid_to   TIMESTAMP WITH TIME ZONE
);
-- Every cap the contract declares, not only the ones a check happens to use.
-- A cap that never reaches the warehouse is a rule no query can test, and
-- logger_ring_capacity and sink_body_bytes sat in the YAML alone until the
-- contract test started deriving its parameters from the YAML itself.
INSERT INTO contract_caps VALUES
    ('events_per_beat',       400, '2026-08-31 05:47:22+00', NULL),
    ('events_per_bye',        100, '2026-08-31 05:47:22+00', NULL),
    ('trace_frames',          120, '2026-08-31 05:47:22+00', NULL),
    ('logger_ring_capacity',  500, '2026-08-31 05:47:22+00', NULL),
    ('sink_body_bytes',   1000000, '2026-08-31 05:47:22+00', NULL);

CREATE OR REPLACE MACRO cap(n) AS
    (SELECT value FROM contract_caps WHERE name = n AND valid_to IS NULL);

-- page_load_seq numbers the page loads in a file. client_id says which one a
-- record belongs to, and it is what decides the number.
--
-- Counting hello records by arrival was the earlier derivation, and it holds
-- only while one browser posts at a time. Two at once share a sink, so after
-- the second hello every record from both carries the same number: the counter
-- moves on hello and on nothing else. Every window in this warehouse partitions
-- on (session_id, page_load_seq), so two players' pulses, interleaved by
-- arrival, read as one page load changing state once a second. DEF-16 reports
-- 333 runs from a session that held one.
--
-- Ranking each client by its first arrival keeps the column meaning what its
-- name says, and keeps the numbers 1, 2, 3 in the order the page loads opened.
-- Two that opened in the same millisecond are told apart by client_id. Their
-- files share the time in the name, so they also share a session_id.
CREATE OR REPLACE VIEW landed AS
WITH counted AS (
    SELECT
        *,
        -- How many page loads have said hello in this file by the time this
        -- record arrives. Zero means the record precedes every hello, which is
        -- the orphan the quarantine names below.
        CAST(sum(CASE WHEN kind = 'hello' THEN 1 ELSE 0 END)
            OVER (PARTITION BY session_id ORDER BY srv ROWS UNBOUNDED PRECEDING)
            AS INTEGER) AS hellos_so_far
    FROM raw
),
identified AS (
    SELECT
        *,
        -- The recorder's own cid when the wire format carries one. Without it
        -- the arrival counter is the only identity available, which is the old
        -- behaviour and the best a record with no cid allows.
        coalesce(cid, session_id || '#' || CAST(hellos_so_far AS VARCHAR)) AS client_id
    FROM counted
),
opened AS (
    SELECT *, min(srv) OVER (PARTITION BY session_id, client_id) AS client_first_srv
    FROM identified
)
SELECT
    * EXCLUDE (client_first_srv, hellos_so_far),
    -- INTEGER, not the HUGEINT a window function returns by default. A HUGEINT
    -- lands as DOUBLE in Parquet, so every consumer downstream casts it back.
    CAST(dense_rank() OVER (PARTITION BY session_id ORDER BY client_first_srv, client_id)
         AS INTEGER)
        AS page_load_seq,
    hellos_so_far = 0 AS precedes_first_hello,
    cid IS NOT NULL AS has_native_client_id
FROM opened;

--------------------------------------------------------------------------------
-- Quarantine. Built before the clean relations, because they are defined as
-- everything that is not in here.
--------------------------------------------------------------------------------
CREATE OR REPLACE TABLE quarantine AS
-- A record that arrives before the first hello of its file. The page was
-- already open when the dev server restarted, so its goodbye landed in a file
-- that never saw it say hello.
--
-- The flag, not `page_load_seq = 0`. The sequence used to start at zero for
-- exactly these records and now ranks page loads from one, so the old test
-- named a number rather than the condition and stopped matching when the
-- number moved. See DEF-16.
SELECT 'landed' AS relation, session_id, page_load_seq, srv, kind,
       'orphan_record_no_hello' AS reason,
       'record precedes the first hello in its session file' AS detail
FROM landed WHERE precedes_first_hello
UNION ALL
SELECT 'pulses', session_id, page_load_seq, srv, kind, 'state_not_in_contract',
       'state=' || coalesce(pulse.state, '<null>')
FROM landed
WHERE pulse IS NOT NULL AND pulse.state NOT IN (SELECT state FROM ref_states)
UNION ALL
SELECT 'pulses', session_id, page_load_seq, srv, kind, 'mode_not_in_contract',
       'mode=' || coalesce(pulse.mode, '<null>')
FROM landed
WHERE pulse IS NOT NULL AND pulse.mode NOT IN (SELECT mode FROM ref_modes)
UNION ALL
SELECT 'pulses', session_id, page_load_seq, srv, kind, 'char_not_in_contract',
       'char=' || coalesce(pulse."char", '<null>')
FROM landed
WHERE pulse IS NOT NULL AND pulse."char" NOT IN (SELECT "char" FROM ref_chars)
UNION ALL
SELECT 'pulses', session_id, page_load_seq, srv, kind, 'boss_not_in_contract',
       'boss=' || pulse.boss
FROM landed
WHERE pulse IS NOT NULL AND pulse.boss IS NOT NULL
  AND pulse.boss NOT IN (SELECT boss FROM ref_bosses)
UNION ALL
SELECT 'alarms', session_id, page_load_seq, srv, kind, 'alarm_class_not_in_contract',
       'class=' || coalesce(class, '<null>')
FROM landed
WHERE kind = 'alarm' AND class NOT IN ('loop-dead', 'logic-freeze', 'no-frames')
UNION ALL
SELECT 'beats', session_id, page_load_seq, srv, kind, 'events_per_beat_over_cap',
       'events=' || CAST(len(events) AS VARCHAR)
FROM landed
WHERE kind = 'beat' AND len(events) > cap('events_per_beat')
UNION ALL
SELECT 'sessions', session_id, page_load_seq, srv, kind, 'events_per_bye_over_cap',
       'events=' || CAST(len(events) AS VARCHAR)
FROM landed
WHERE kind = 'bye' AND len(events) > cap('events_per_bye')
UNION ALL
SELECT 'spans', session_id, page_load_seq, srv, kind, 'trace_frames_over_cap',
       'frames=' || CAST(trace.frames AS VARCHAR)
FROM landed
WHERE trace IS NOT NULL AND trace.frames > cap('trace_frames')
UNION ALL
-- Default-deny, made visible. An origin no reference row names still reaches
-- the relations, because a page load is evidence whatever served it, but it is
-- reported here rather than passed over in silence.
SELECT 'sessions', session_id, page_load_seq, srv, kind, 'origin_not_in_reference',
       'origin=' || origin_of(href)
FROM landed
WHERE kind = 'hello' AND origin_of(href) NOT IN (SELECT origin FROM ref_origins)
UNION ALL
SELECT 'landed', session_id, page_load_seq, srv, kind, 'srv_missing', 'srv IS NULL'
FROM landed WHERE srv IS NULL;

-- Everything downstream reads this, never landed directly. The two conditions
-- are the two quarantine reasons that apply to a whole record, so clean and
-- quarantine stay each other's complement and the counts reconcile.
CREATE OR REPLACE VIEW clean AS
SELECT * FROM landed
WHERE NOT precedes_first_hello AND srv IS NOT NULL;

--------------------------------------------------------------------------------
-- The documented relations.
--------------------------------------------------------------------------------

-- One row per page load, not per file.
CREATE OR REPLACE TABLE sessions AS
WITH hello AS (
    SELECT session_id, session_date, page_load_seq, client_id, has_native_client_id,
           srv AS hello_srv, wall AS hello_wall, href, origin_of(href) AS origin, ua, dpr,
           -- Optional on the wire, NULL on a recording made before they existed.
           -- TRY_CAST, because anyone can post to the public server and one bad
           -- value must not stop the build.
           CAST(build AS VARCHAR) AS build, TRY_CAST(notice AS INTEGER) AS notice
    FROM clean WHERE kind = 'hello'
),
farewell AS (
    SELECT session_id, page_load_seq, min(srv) AS bye_srv, count(*) AS bye_count
    FROM clean WHERE kind = 'bye' GROUP BY ALL
),
activity AS (
    SELECT session_id, page_load_seq,
           max(srv) AS last_srv,
           count(*) FILTER (kind = 'beat')  AS beats,
           count(*) FILTER (kind = 'alarm') AS alarms,
           count(*) FILTER (kind = 'err')   AS errors
    FROM clean GROUP BY ALL
)
SELECT h.*,
       -- The reference decides the class and the publish decision, never this
       -- file. A LEFT JOIN that misses leaves both NULL, and both coalesce to
       -- the deny answer, so an origin nobody listed can never publish itself.
       coalesce(o.kind, 'unlisted')                             AS origin_kind,
       coalesce(o.may_publish, false)                           AS origin_may_publish,
       f.bye_srv,
       a.last_srv, a.beats, a.alarms, a.errors,
       f.bye_srv IS NOT NULL                                    AS ended_cleanly,
       (coalesce(f.bye_srv, a.last_srv) - h.hello_srv) / 1000.0 AS duration_s
FROM hello h
LEFT JOIN ref_origins o ON o.origin = h.origin
LEFT JOIN farewell f USING (session_id, page_load_seq)
LEFT JOIN activity a USING (session_id, page_load_seq);

CREATE OR REPLACE TABLE beats AS
SELECT session_id, session_date, page_load_seq, client_id,
       srv, wall, perf, raf, vis, len(events) AS event_count
FROM clean WHERE kind = 'beat';

-- pulse rides on both beat and alarm.
CREATE OR REPLACE TABLE pulses AS
SELECT session_id, page_load_seq, client_id, srv, kind,
       pulse.state, pulse.mode, pulse."char", pulse."map",
       pulse.t, pulse.lastTs, pulse.live, pulse.held, pulse.hp, pulse.kills,
       pulse.crows, pulse.skels, pulse.soldiers, pulse.arrows, pulse.boss
FROM clean WHERE pulse IS NOT NULL;

-- The LogEvent ring, drained. Event id is unique per page load, not per file.
--
-- The casts matter on a source where no record carries an event. The JSON reader
-- then finds no element type, every field reads as JSON, and the kill windows in
-- 22_gold.sql cannot subtract one timestamp from another.
CREATE OR REPLACE TABLE events AS
SELECT session_id, page_load_seq, client_id, drained_srv, drained_by,
       CAST(e.id AS BIGINT) AS id, CAST(e.level AS VARCHAR) AS level,
       CAST(e."timestamp" AS BIGINT) AS "timestamp", CAST(e.source AS VARCHAR) AS source,
       CAST(e.message AS VARCHAR) AS message, CAST(e.code AS VARCHAR) AS code
FROM (
    SELECT session_id, page_load_seq, client_id, srv AS drained_srv, kind AS drained_by,
           unnest(events) AS e
    FROM clean WHERE events IS NOT NULL AND len(events) > 0
);

CREATE OR REPLACE TABLE alarms AS
SELECT session_id, page_load_seq, client_id, srv, wall, perf, class,
       trace.level AS trace_level, trace.frames AS trace_frames
FROM clean WHERE kind = 'alarm';

CREATE OR REPLACE TABLE blockers AS
SELECT session_id, page_load_seq, client_id, srv, class,
       blockers.frozen, blockers.charging, blockers.dashing, blockers.buried,
       blockers.snipeKeyHeld, blockers.snipeKeyName,
       len(blockers.heldKeys) AS held_key_count,
       blockers.x, blockers.y
FROM clean WHERE blockers IS NOT NULL;

CREATE OR REPLACE TABLE errors AS
SELECT session_id, page_load_seq, client_id, srv, wall, msg, stack,
       regexp_extract(stack, 'at ([A-Za-z0-9_.$]+) \(', 1)                    AS top_frame,
       regexp_extract(stack, '([A-Za-z0-9_.-]+\.(?:ts|js):\d+:\d+)', 1)       AS top_location
FROM clean WHERE kind = 'err';

--------------------------------------------------------------------------------
-- Frame spans, from two places.
--
-- alarm records carry trace.spans as a typed struct, but there are only four
-- alarms in the whole fixture set, far too few for a percentile. The recorder
-- also writes a trace summary into the log ring roughly once a second, and that
-- summary survives in the beat drain as formatted text. Parsing it is what makes
-- a real distribution possible: 663 summaries, six sections each.
--------------------------------------------------------------------------------
-- event_id keys a beat_trace row. One beat can drain two trace summaries, and
-- only the id of the event that carried each one tells them apart. An alarm
-- carries one trace and no event, so its rows leave event_id NULL and srv keys
-- them. The key is session_id, page_load_seq, srv, origin, event_id, span.
CREATE OR REPLACE TABLE spans AS
SELECT session_id, page_load_seq, client_id, srv, 'alarm_trace' AS origin,
       CAST(NULL AS BIGINT) AS event_id,
       s.name AS span, s.ms, s.ms_max, frames
FROM (
    SELECT session_id, page_load_seq, client_id, srv, trace.frames AS frames,
           unnest([
               {'name': 'sim',      'ms': trace.spans.sim.ms,      'ms_max': trace.spans.sim.msMax},
               {'name': 'tiles',    'ms': trace.spans.tiles.ms,    'ms_max': trace.spans.tiles.msMax},
               {'name': 'fog',      'ms': trace.spans.fog.ms,      'ms_max': trace.spans.fog.msMax},
               {'name': 'bodies',   'ms': trace.spans.bodies.ms,   'ms_max': trace.spans.bodies.msMax},
               {'name': 'vignette', 'ms': trace.spans.vignette.ms, 'ms_max': trace.spans.vignette.msMax},
               {'name': 'hud',      'ms': trace.spans.hud.ms,      'ms_max': trace.spans.hud.msMax}
           ]) AS s
    FROM clean WHERE trace IS NOT NULL
)
UNION ALL
SELECT session_id, page_load_seq, client_id, srv, 'beat_trace' AS origin,
       event_id, p.span, CAST(p.ms AS DOUBLE), CAST(p.ms_max AS DOUBLE), frames
FROM (
    SELECT session_id, page_load_seq, client_id, srv, event_id, frames,
           regexp_extract(
               row_text,
               '^(\w+)\s+([0-9.]+)ms\s+max\s+([0-9.]+)\s+(\d+) fill\s+(\d+) img\s+([0-9.]+)Mpx',
               ['span', 'ms', 'ms_max', 'fill', 'img', 'mpx']
           ) AS p
    FROM (
        SELECT session_id, page_load_seq, client_id, srv, event_id,
               CAST(regexp_extract(message, '^(\d+) frames', 1) AS INTEGER) AS frames,
               unnest(from_json(row_json, '["VARCHAR"]')) AS row_text
        FROM (
            SELECT session_id, page_load_seq, client_id, srv, e.id AS event_id,
                   e.message AS message, e.data['rows'] AS row_json
            FROM (
                SELECT session_id, page_load_seq, client_id, srv, unnest(events) AS e
                FROM clean WHERE events IS NOT NULL AND len(events) > 0
            )
            WHERE e.source = 'trace' AND e.data['rows'] IS NOT NULL
        )
    )
)
WHERE p.span <> '';

--------------------------------------------------------------------------------
-- Reconciliation, so the counts are visible rather than claimed.
--------------------------------------------------------------------------------
CREATE OR REPLACE VIEW contract_reconciliation AS
SELECT (SELECT count(*) FROM landed)                               AS landed_records,
       (SELECT count(*) FROM clean)                                AS clean_records,
       (SELECT count(*) FROM quarantine WHERE relation = 'landed') AS quarantined_records,
       (SELECT count(*) FROM quarantine)                           AS quarantine_rows_all,
       (SELECT count(*) FROM clean) + (SELECT count(*) FROM quarantine WHERE relation = 'landed')
         = (SELECT count(*) FROM landed)                           AS reconciles;
