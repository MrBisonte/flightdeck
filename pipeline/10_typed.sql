-- Typed layer: the relational model the playbook documents, plus the contract.
--
-- Two ideas carry this layer.
--
-- 1. A session file is not always a page load. The first sink wrote one file per
--    server process, and one such file holds every page load that happened
--    during it. The fixtures hold 17 hello records across 4 files. Event ids
--    restart at 1 on every page load, so the file name cannot key anything. The
--    current sink writes one file per page load, and both kinds load. client_id is
--    the page load's identity, a hash of the recorder's own cid; page_load_seq ranks
--    those clients by when each one first arrived.
--
-- 2. Nothing is dropped. A broken record is written to quarantine with a reason
--    and leaves every clean relation, so the counts always reconcile:
--    clean + quarantined = landed. A record that carries a value the contract
--    does not know is not broken. It stays, and unknown_values names the value.

CREATE OR REPLACE VIEW raw AS
SELECT * FROM read_parquet('warehouse/raw/**/*.parquet', hive_partitioning = true);

-- Reference dimensions, the second source. Documented domain, not observed values.
CREATE OR REPLACE VIEW ref_modes  AS SELECT * FROM read_csv('fixtures/reference/modes.csv');
-- app_states.csv, characters.csv, boss_kinds.csv and maps.csv hold one row per
-- version, each with the dates it was valid in the game. The _versions views
-- carry every row for 21_gold_dimensions.sql. ref_states, ref_chars, ref_bosses and ref_maps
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

-- A name the page sent: a state, a map, an event type. Every one the game has is
-- a single word, so anything else is text a stranger posted, and the published
-- files are no place for it. The record stays and unknown_values counts it. The
-- raw layer holds the text.
CREATE OR REPLACE MACRO wire_name(sent) AS
    CASE WHEN regexp_full_match(sent, '[A-Za-z0-9_-]{1,32}') THEN sent
         WHEN sent IS NOT NULL THEN 'withheld' END;

-- The build id, 0.1.0+5945a17 or 0.1.0+unknown, under the same rule.
CREATE OR REPLACE MACRO build_name(sent) AS
    CASE WHEN regexp_full_match(sent, '[0-9]+\.[0-9]+\.[0-9]+\+[0-9a-z]{7}') THEN sent
         WHEN sent IS NOT NULL THEN 'withheld' END;

-- A trace summary is an event of the source trace: `120 frames` as the message, and
-- one line of text per frame section in data.rows. spans reads both through these
-- two macros. scripts/recording_rows.py uses them too, to build the text again for
-- the public store, so the store keeps what spans reads and nothing else.
CREATE OR REPLACE MACRO trace_frames(message) AS
    TRY_CAST(regexp_extract(message, '^(\d+) frames', 1) AS INTEGER);
CREATE OR REPLACE MACRO trace_row(row_text) AS
    regexp_extract(
        row_text,
        '^(\w+)\s+([0-9.]+)ms\s+max\s+([0-9.]+)\s+(\d+) fill\s+(\d+) img\s+([0-9.]+)Mpx',
        ['span', 'ms', 'ms_max', 'fill', 'img', 'mpx']);

-- The identity of a page load, safe to publish. The first 8 characters of the
-- cid are the code a player quotes to have a recording deleted, and the whole cid
-- is what lets a sender add to that recording. So the cid stays in the raw layer
-- and everything after it carries this hash. 32 hex digits are 128 bits, as many
-- as a UUID has.
CREATE OR REPLACE MACRO page_load_hash(cid) AS left(sha256(cid), 32);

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
-- cap() reads the value still in force. 21_gold_dimensions.sql keeps the rest as history.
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
            OVER (PARTITION BY session_id ORDER BY srv, record_id ROWS UNBOUNDED PRECEDING)
            AS INTEGER) AS hellos_so_far
    FROM raw
),
identified AS (
    SELECT
        *,
        -- The hash of the recorder's own cid when the record carries one. Without it
        -- the arrival counter is the only identity available, which is the old
        -- behaviour and the best a record with no cid allows.
        coalesce(page_load_hash(cid), session_id || '#' || CAST(hellos_so_far AS VARCHAR)) AS client_id
    FROM counted
),
opened AS (
    SELECT *, min(srv) OVER (PARTITION BY session_id, client_id) AS client_first_srv
    FROM identified
)
SELECT
    * EXCLUDE (client_first_srv, hellos_so_far, cid, wire)
      REPLACE (wire_name(kind) AS kind, wire_name(class) AS class, wire_name(vis) AS vis,
               wire_name(ua) AS ua,
               build_name(build) AS build,
               CASE WHEN pulse IS NOT NULL THEN struct_update(pulse,
                   state := wire_name(pulse.state), "mode" := wire_name(pulse."mode"),
                   "map" := wire_name(pulse."map"), "char" := wire_name(pulse."char"),
                   boss := wire_name(pulse.boss)) END AS pulse),
    -- INTEGER, not the HUGEINT a window function returns by default. A HUGEINT
    -- lands as DOUBLE in Parquet, so every consumer downstream casts it back.
    CAST(dense_rank() OVER (PARTITION BY session_id ORDER BY client_first_srv, client_id)
         AS INTEGER)
        AS page_load_seq,
    hellos_so_far = 0 AS precedes_first_hello,
    cid IS NOT NULL AS has_native_client_id
FROM opened;

--------------------------------------------------------------------------------
-- Broken records. Built before the clean relations, because they are defined as
-- everything that is not in here.
--------------------------------------------------------------------------------

-- Mirrored from required_fields in contracts/flight_log.yml, the same way the
-- caps are. tests/test_contract_enforcement.py asserts these agree.
CREATE OR REPLACE TABLE contract_required_fields (kind VARCHAR, field VARCHAR);
INSERT INTO contract_required_fields VALUES
    ('all',   'kind'), ('all',   'srv'),
    ('hello', 'wall'), ('hello', 'href'), ('hello', 'ua'),  ('hello', 'dpr'),
    ('beat',  'wall'), ('beat',  'perf'), ('beat',  'raf'), ('beat',  'vis'),
    ('beat',  'events'),
    ('alarm', 'class'), ('alarm', 'wall'), ('alarm', 'perf'), ('alarm', 'pulse'),
    ('alarm', 'blockers'), ('alarm', 'trace'), ('alarm', 'events'),
    ('err',   'wall'), ('err',   'msg'), ('err',   'events'),
    ('bye',   'wall'), ('bye',   'events');

-- One row per rule a record breaks. rule_seq orders the rules, so a record that
-- breaks two always reports the same one first.
CREATE OR REPLACE TABLE record_breaks AS
WITH absent AS (
    SELECT record_id, kind,
           unnest([CASE WHEN kind     IS NULL THEN 'kind'     END,
                   CASE WHEN wall     IS NULL THEN 'wall'     END,
                   CASE WHEN perf     IS NULL THEN 'perf'     END,
                   CASE WHEN raf      IS NULL THEN 'raf'      END,
                   CASE WHEN vis      IS NULL THEN 'vis'      END,
                   CASE WHEN href     IS NULL THEN 'href'     END,
                   CASE WHEN ua       IS NULL THEN 'ua'       END,
                   CASE WHEN dpr      IS NULL THEN 'dpr'      END,
                   CASE WHEN pulse    IS NULL THEN 'pulse'    END,
                   CASE WHEN events   IS NULL THEN 'events'   END,
                   CASE WHEN class    IS NULL THEN 'class'    END,
                   CASE WHEN blockers IS NULL THEN 'blockers' END,
                   CASE WHEN trace    IS NULL THEN 'trace'    END,
                   CASE WHEN msg      IS NULL THEN 'msg'      END]) AS field
    FROM landed
)
SELECT 1 AS rule_seq, record_id, 'landed' AS relation, 'srv_missing' AS reason,
       'srv IS NULL' AS detail
FROM landed WHERE srv IS NULL
UNION ALL
-- A record that arrives before the first hello of its file. The page was
-- already open when the dev server restarted, so its goodbye landed in a file
-- that never saw it say hello.
--
-- The flag, not `page_load_seq = 0`. The sequence used to start at zero for
-- exactly these records and now ranks page loads from one, so the old test
-- named a number rather than the condition and stopped matching when the
-- number moved. See DEF-16.
SELECT 2, record_id, 'landed', 'orphan_record_no_hello',
       'record precedes the first hello in its session file'
FROM landed WHERE precedes_first_hello
UNION ALL
-- srv has its own reason above, so it is not named twice.
SELECT 3, a.record_id, 'landed', 'required_field_missing',
       'missing=' || string_agg(a.field, ', ' ORDER BY a.field)
FROM absent a
JOIN contract_required_fields r ON r.field = a.field AND (r.kind = 'all' OR r.kind = a.kind)
GROUP BY a.record_id
UNION ALL
SELECT 4, record_id, 'beats', 'events_per_beat_over_cap', 'events=' || len(events)
FROM landed WHERE kind = 'beat' AND len(events) > cap('events_per_beat')
UNION ALL
SELECT 5, record_id, 'sessions', 'events_per_bye_over_cap', 'events=' || len(events)
FROM landed WHERE kind = 'bye' AND len(events) > cap('events_per_bye')
UNION ALL
SELECT 6, record_id, 'spans', 'trace_frames_over_cap', 'frames=' || trace.frames
FROM landed WHERE trace.frames > cap('trace_frames');

-- One row per broken record, never two. reason is the first rule it breaks and
-- detail names them all.
--
-- Every reason here takes the whole record out of the clean relations. A record
-- over a cap used to be listed here and counted in clean as well, and the sum
-- held only because the reconciliation left those rows out. The recorder cannot
-- write such a record, so nothing in it can be trusted, its pulse included. Now
-- the claim needs no filter, and a reader can check it with three counts:
-- clean + quarantine = landed.
CREATE OR REPLACE TABLE quarantine AS
WITH broken AS (
    SELECT record_id,
           arg_min(relation, rule_seq)                AS relation,
           arg_min(reason, rule_seq)                  AS reason,
           string_agg(detail, '; ' ORDER BY rule_seq) AS detail
    FROM record_breaks GROUP BY record_id
)
SELECT b.relation, l.session_id, l.page_load_seq, l.srv, l.kind, b.reason, b.detail
FROM landed l
JOIN broken b USING (record_id);

-- Everything downstream reads this, never landed directly.
CREATE OR REPLACE VIEW clean AS
SELECT * FROM landed
WHERE record_id NOT IN (SELECT record_id FROM record_breaks);

--------------------------------------------------------------------------------
-- Unknown values. A new boss is not a broken record. It is a contract that has
-- not caught up with the game, so the record stays and the value is named here.
--------------------------------------------------------------------------------

-- The log ring holds two things. attachToEvents in src/sim/log.ts writes each
-- game event with the source EventBus and the event type as the message. Every
-- other source is a diagnostic line in free text: `tab visible` from recorder,
-- `1 frames` from trace, `menu -> playing` from transitionTo.
CREATE OR REPLACE MACRO is_game_event(source) AS source = 'EventBus';

-- One row per clean record and unknown value. The field names are the list names
-- in contracts/game_schema.json, plus kind and origin.
CREATE OR REPLACE TABLE record_flags AS
WITH carried AS (
    SELECT record_id, srv, 'kind' AS field, kind AS value FROM clean
    UNION ALL
    SELECT record_id, srv, 'state', coalesce(pulse.state, '<null>')  FROM clean WHERE pulse IS NOT NULL
    UNION ALL
    SELECT record_id, srv, 'mode',  coalesce(pulse.mode, '<null>')   FROM clean WHERE pulse IS NOT NULL
    UNION ALL
    SELECT record_id, srv, 'map',   coalesce(pulse."map", '<null>')  FROM clean WHERE pulse IS NOT NULL
    UNION ALL
    SELECT record_id, srv, 'char',  coalesce(pulse."char", '<null>') FROM clean WHERE pulse IS NOT NULL
    UNION ALL
    -- No boss on the field is the normal case, so NULL is a known value here.
    SELECT record_id, srv, 'boss',  pulse.boss FROM clean WHERE pulse.boss IS NOT NULL
    UNION ALL
    SELECT record_id, srv, 'alarm_class', class FROM clean WHERE kind = 'alarm'
    UNION ALL
    SELECT record_id, srv, 'origin', origin_of(href) FROM clean WHERE kind = 'hello'
    UNION ALL
    SELECT record_id, srv, 'event', coalesce(wire_name(e.message), '<null>')
    FROM (SELECT record_id, srv, unnest(events) AS e FROM clean)
    WHERE is_game_event(e.source)
),
known AS (
    SELECT DISTINCT 'kind' AS field, kind AS value FROM contract_required_fields WHERE kind <> 'all'
    UNION ALL SELECT 'state',       state  FROM ref_states
    UNION ALL SELECT 'mode',        mode   FROM ref_modes
    UNION ALL SELECT 'map',         "map"  FROM ref_maps
    UNION ALL SELECT 'char',        "char" FROM ref_chars
    UNION ALL SELECT 'boss',        boss   FROM ref_bosses
    UNION ALL SELECT 'alarm_class', class  FROM ref_alarm_classes
    UNION ALL SELECT 'origin',      origin FROM ref_origins
    UNION ALL SELECT 'event',       event  FROM ref_events
)
SELECT DISTINCT c.record_id, c.srv, c.field, c.value
FROM carried c
ANTI JOIN known k ON k.field = c.field AND k.value = c.value;

-- The list to act on: each row is a value to add to the contract, or a defect in
-- the game. records counts records, so a beat that drains the same unknown event
-- twice counts once.
CREATE OR REPLACE VIEW unknown_values AS
SELECT field, value, count(*) AS records, min(srv) AS first_srv, max(srv) AS last_srv
FROM record_flags
GROUP BY field, value
ORDER BY field, value;

--------------------------------------------------------------------------------
-- The documented relations.
--------------------------------------------------------------------------------

-- One row per page load, not per file.
CREATE OR REPLACE TABLE sessions AS
WITH hello AS (
    SELECT session_id, session_date, page_load_seq, client_id, has_native_client_id,
           srv AS hello_srv, wall AS hello_wall, href, origin_of(href) AS origin, ua, dpr,
           -- Optional on the wire, NULL on a recording made before they existed.
           build, notice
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
SELECT record_id, session_id, page_load_seq, client_id, srv, kind,
       pulse.state, pulse.mode, pulse."char", pulse."map",
       pulse.t, CAST(pulse.lastTs AS BIGINT) AS lastTs, pulse.live, pulse.held,
       CAST(pulse.hp AS BIGINT) AS hp, CAST(pulse.kills AS BIGINT) AS kills,
       pulse.crows, pulse.skels, pulse.soldiers, pulse.arrows, pulse.boss
FROM clean WHERE pulse IS NOT NULL;

-- The LogEvent ring, drained. Event id is unique per page load, not per file.
--
-- timestamp is the page's own clock. arrived_ts is the same moment on the server
-- clock: the page stamps each record with wall as it sends it and the sink adds
-- srv, so srv - wall is how far the two clocks sit apart, the trip included.
-- Whatever places an event against srv reads arrived_ts. A page a minute slow
-- would otherwise have no event inside any of its runs.
CREATE OR REPLACE TABLE events AS
SELECT session_id, page_load_seq, client_id, drained_srv, drained_by,
       CAST(e.id AS BIGINT) AS id, e.level, CAST(e."timestamp" AS BIGINT) AS "timestamp",
       CAST(e."timestamp" AS BIGINT) + drained_srv - wall AS arrived_ts,
       e.source, e.message, e.code
FROM (
    SELECT session_id, page_load_seq, client_id, srv AS drained_srv, kind AS drained_by,
           wall, unnest(events) AS e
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

-- A section of a frame takes milliseconds. A day is no frame time, and one such value
-- would move every average and break the exporters. The record keeps it.
CREATE OR REPLACE MACRO is_frame_ms(ms) AS coalesce(ms BETWEEN 0 AND 86400000, false);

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
       wire_name(s.key) AS span, s.value.ms AS ms, s.value.msMax AS ms_max,
       CAST(frames AS BIGINT) AS frames
FROM (
    SELECT session_id, page_load_seq, client_id, srv, trace.frames AS frames,
           unnest(map_entries(trace.spans)) AS s
    FROM clean WHERE trace IS NOT NULL
)
WHERE is_frame_ms(s.value.ms) AND is_frame_ms(s.value.msMax)
UNION ALL
SELECT session_id, page_load_seq, client_id, srv, 'beat_trace' AS origin,
       event_id, wire_name(p.span), TRY_CAST(p.ms AS DOUBLE), TRY_CAST(p.ms_max AS DOUBLE), frames
FROM (
    SELECT session_id, page_load_seq, client_id, srv, event_id, frames,
           trace_row(row_text) AS p
    FROM (
        SELECT session_id, page_load_seq, client_id, srv, event_id,
               trace_frames(message) AS frames,
               unnest(from_json(row_json, '["VARCHAR"]')) AS row_text
        FROM (
            SELECT session_id, page_load_seq, client_id, srv, CAST(e.id AS BIGINT) AS event_id,
                   e.message AS message, e.data['rows'] AS row_json
            FROM (
                SELECT session_id, page_load_seq, client_id, srv, unnest(events) AS e
                FROM clean WHERE events IS NOT NULL AND len(events) > 0
            )
            WHERE e.source = 'trace' AND e.data['rows'] IS NOT NULL
        )
    )
)
-- A malformed row gives an empty span or a number that does not parse.
WHERE p.span <> '' AND is_frame_ms(TRY_CAST(p.ms AS DOUBLE))
  AND is_frame_ms(TRY_CAST(p.ms_max AS DOUBLE));

--------------------------------------------------------------------------------
-- Reconciliation, so the counts are visible rather than claimed.
--------------------------------------------------------------------------------
-- clean and quarantine are counted apart, so the sum can fail. flagged_records is
-- part of clean_records: those records carry an unknown value and are kept.
CREATE OR REPLACE VIEW contract_reconciliation AS
WITH counted AS (
    SELECT (SELECT count(*) FROM landed)                           AS landed_records,
           (SELECT count(*) FROM clean)                            AS clean_records,
           (SELECT count(DISTINCT record_id) FROM record_breaks)   AS quarantined_records,
           (SELECT count(*) FROM quarantine)                       AS quarantine_rows_all,
           (SELECT count(DISTINCT record_id) FROM record_flags)    AS flagged_records
)
SELECT *,
       clean_records + quarantine_rows_all = landed_records
         AND quarantine_rows_all = quarantined_records             AS reconciles
FROM counted;
