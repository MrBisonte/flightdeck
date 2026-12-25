-- Raw layer: land the flight logs as Hive partitioned Parquet, unaltered.
--
-- wire is the line as the sink wrote it, so a field nobody listed here is still
-- on disk. A line from the recording store is the exception: scripts/recordings.py
-- built it again without such fields. The other columns are that line read under one fixed schema, plus the
-- partition keys and record_id, a number per record. The wire gives a record no
-- identity of its own, and the contract has to say which records it holds back.
-- The number follows srv. Two records of one millisecond follow wall and perf,
-- the clocks of the page that sent them, so a rebuild puts them in one order.
--
-- Why srv. The log carries four clocks. wall, perf and the event timestamps are
-- all written by the page, so a stalled, throttled or clock-skewed browser
-- reports whatever it believes. srv is stamped by the dev server on arrival and
-- is the one clock the page cannot influence. It is therefore the partition key
-- and the ordering key, the same reason a warehouse orders on ingestion time
-- rather than on a timestamp supplied by the client.

-- srv as a point in time. srv is epoch milliseconds, and every layer that
-- compares it with a date or prints it reads it through this one conversion.
CREATE OR REPLACE MACRO srv_time(srv) AS to_timestamp(srv / 1000.0);

-- Every field of the wire format, with its type.
--
-- Fixed, not inferred. The deployed sink takes a POST from anyone, and a reader
-- that infers types lets one text in a number field change the type of the whole
-- column, which stops every layer after this one. Here a value of the wrong type
-- reads as NULL, in that record only. A field the source never sent reads as
-- NULL too, so a log with no alarm still has a class column.
--
-- A clock is DECIMAL(15,0), which ends in the year 33658. A larger number would
-- pass as a BIGINT and then overflow the first subtraction.
--
-- contracts/wire_schema.jsonl holds one full record of each kind, and
-- tests/test_hostile_records.py asserts that every field in it is named here.
CREATE OR REPLACE MACRO read_wire(line) AS TRY_CAST(line AS STRUCT(
    cid VARCHAR, kind VARCHAR, srv DECIMAL(15,0), wall DECIMAL(15,0),
    href VARCHAR, ua VARCHAR, dpr DOUBLE, build VARCHAR, notice INTEGER,
    perf DECIMAL(15,0), raf INTEGER, vis VARCHAR, dropped INTEGER,
    pulse STRUCT(
        state VARCHAR, "mode" VARCHAR, "map" VARCHAR, "char" VARCHAR, t DOUBLE,
        lastTs DECIMAL(15,0), live BOOLEAN, held INTEGER, hp INTEGER, kills INTEGER,
        crows INTEGER, skels INTEGER, soldiers INTEGER, arrows INTEGER, boss VARCHAR),
    events STRUCT(
        id INTEGER, "level" VARCHAR, "timestamp" DECIMAL(15,0), "source" VARCHAR,
        message VARCHAR, "data" MAP(VARCHAR, JSON), code VARCHAR)[],
    class VARCHAR,
    blockers STRUCT(
        frozen DOUBLE, charging BOOLEAN, dashing DOUBLE, buried BOOLEAN,
        snipeKeyHeld BOOLEAN, snipeKeyName VARCHAR, heldKeys VARCHAR[],
        x DOUBLE, y DOUBLE, state VARCHAR, "char" VARCHAR, "map" VARCHAR),
    -- spans is one entry per frame section. MAP, because all six have one shape.
    trace STRUCT(
        "level" VARCHAR, frames INTEGER,
        spans MAP(VARCHAR, STRUCT(
            ms DOUBLE, msMax DOUBLE, fillRect DOUBLE, drawImage DOUBLE,
            fill DOUBLE, stroke DOUBLE, px DOUBLE))),
    msg VARCHAR, stack VARCHAR));

-- The recording store, the second source of play. scripts/recordings.py writes it
-- and docs/recordings.md describes it. demo.sh sets store_recordings only when the
-- files are there. Without the variable this view has no rows, so a build with no
-- store and no network reads the fixtures alone.
--
-- query() picks the source, because read_parquet fails on a path with no file.
CREATE OR REPLACE VIEW stored_lines AS
SELECT * FROM query(CASE WHEN getvariable('store_recordings') IS NULL
    THEN 'SELECT CAST(NULL AS VARCHAR) AS session_id, CAST(NULL AS JSON) AS line WHERE false'
    ELSE 'SELECT session_id, CAST(wire AS JSON) AS line
          FROM read_parquet(getvariable(''store_recordings''))' END);

-- When the copy from the game server last succeeded, always one row. NULL means
-- that this build read no store. A table, so it outlives the variable.
CREATE OR REPLACE TABLE fetch_status AS
SELECT * FROM query(CASE WHEN getvariable('store_last_fetch') IS NULL
    THEN 'SELECT CAST(NULL AS TIMESTAMPTZ) AS last_success_at,
                 CAST(NULL AS INTEGER) AS recordings_copied,
                 CAST(NULL AS INTEGER) AS recordings_refused'
    ELSE 'SELECT last_success_at, recordings_copied, recordings_refused
          FROM read_parquet(getvariable(''store_last_fetch''))' END);

CREATE OR REPLACE VIEW raw_landed AS
WITH lines AS (
    -- Session identity is the time in the file name. The sink has written two
    -- kinds of name: session-<ISO>.jsonl holds every page load of one server
    -- process, and session-<ISO>_<cid>.jsonl holds one page load. The id stops
    -- before the cid in both, because the records carry the cid themselves.
    --
    -- ignore_errors keeps a line that is not JSON as a NULL. A machine that stops
    -- in the middle of a write leaves one. It has no srv, so quarantine names it.
    SELECT regexp_extract(filename,
                          'session-([0-9TZ:.-]+)(?:_[0-9A-Za-z-]{8,64})?\.jsonl$', 1)
               AS session_id,
           json AS line
    FROM read_ndjson_objects(getvariable('raw_glob'), filename = true,
                             ignore_errors = true, maximum_object_size = 20000000)
    UNION ALL
    SELECT session_id, line FROM stored_lines
),
parsed AS (
    SELECT session_id, CAST(line AS VARCHAR) AS wire, unnest(read_wire(line))
    FROM lines
)
SELECT
    session_id,
    CAST(srv_time(srv) AS DATE)                                  AS session_date,
    * EXCLUDE (session_id)
      REPLACE (CAST(srv AS BIGINT) AS srv, CAST(wall AS BIGINT) AS wall,
               CAST(perf AS BIGINT) AS perf)
FROM parsed;

COPY (
    SELECT row_number() OVER (ORDER BY session_id, srv, wall, perf) AS record_id, *
    FROM raw_landed ORDER BY session_id, srv
)
TO 'warehouse/raw'
    (FORMAT PARQUET,
     PARTITION_BY (session_date, session_id),
     OVERWRITE_OR_IGNORE,
     COMPRESSION ZSTD);
