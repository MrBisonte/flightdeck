# flightdeck: High-Level Architecture Document

Version: 1.0   Status: Draft   Date: 2026-09-09
Author: alex   Reviewers: none

---

## 1. Purpose and Scope

A browser game writes a flight log while somebody plays it. The page that writes
that log can report the wrong time. It can freeze, sleep, or run in a background
tab that the browser slows down. This system reads the log, checks every record
against a written contract, and publishes the result as open Parquet.

In scope: ingestion, the contract, the relational model, and the three consumers.
Out of scope: the game itself, the recorder inside it, and the sink that receives
the HTTP posts. Those live in the `crow-archer` repository.

> **Decision.** The pipeline orders every record on `srv`, the arrival timestamp
> the sink writes. The page cannot influence `srv`. The rejected alternative was
> `wall`, the page clock, which a frozen or sleeping machine reports wrongly.

---

## 2. End-to-End Flow

```mermaid
flowchart LR
  game([browser game]) --> sink[flight sink]
  sink --> file[(session JSONL)]
  file --> raw[(raw Parquet)]
  file --> store[(recording store)]
  store --> raw
  raw --> landed[landed]
  landed --> clean[clean]
  landed --> quarantine[(quarantine)]
  clean --> entities[(entity tables)]
  entities --> curated[curated views]
  entities --> gold[gold dimensions and facts]
  curated --> published[(curated Parquet)]
  gold --> published
  curated --> postgres[(PostgreSQL)]
  published --> site([site])
  published --> exporters([exporters])
```

This diagram shows the order of the steps. The table below names the transport
each one uses, so the arrows here carry no notation.

| # | Step | Transport | Reads | Writes | Rule it applies |
|---|---|---|---|---|---|
| 1 | The recorder posts a batch | HTTP POST, `fetch` or `sendBeacon`, push | game state | HTTP body | At most 1,000,000 bytes per body |
| 2 | The sink appends one JSON object per line | local file append, push | HTTP body | `fixtures/raw/*.jsonl` | The sink stamps `srv` on arrival |
| 3 | `00_raw.sql` reads each line under one fixed schema | DuckDB `read_ndjson_objects`, in process, pull | JSONL | `warehouse/raw/**/*.parquet` | A value of the wrong type reads as NULL in that record only. The column `wire` keeps the line as it arrived. A record from the recording store comes from step 3a |
| 3a | `scripts/recordings.py` copies each closed recording, once a day | HTTPS GET from the game server, then `gh` to the GitHub Releases | session JSONL | `recordings-YYYY-MM.parquet` | Each record is built again without free text. [recordings.md](recordings.md) has the rules |
| 4 | `10_typed.sql` builds `landed` | DuckDB SQL, in process | `raw` | `landed` view | `client_id` is a hash of the recorder's `cid`, a name with other characters becomes `withheld`, and `page_load_seq` ranks each client by its first arrival |
| 5 | `10_typed.sql` writes `quarantine` | DuckDB SQL, in process | `landed` | `quarantine` table | Six contract rules, each with a reason. One row per broken record |
| 6 | `10_typed.sql` defines `clean` | DuckDB SQL, in process | `landed`, `quarantine` | `clean` view | `clean` is `landed` minus `quarantine` |
| 7 | `10_typed.sql` unnests `clean` into eight entities | DuckDB SQL, in process | `clean` | 8 tables | Four nested columns flatten into child rows |
| 8 | `20_curated.sql` defines thirteen views | DuckDB SQL, in process | entities | views | Every business number lives here, and only here |
| 9 | `21_gold_dimensions.sql` to `24_gold_pages.sql` build 40 tables and views: dimensions, facts and metric views | DuckDB SQL, in process | entities, reference views | tables | The run grain, which a page load does not give |
| 10 | `25_publish.sql` copies 48 relations to Parquet | `COPY` to local disk, push | views, tables | `warehouse/curated/*.parquet` | ZSTD compression |
| 11 | `30_load_postgres.py` loads every published relation | libpq over TCP 55432, push | Parquet | PostgreSQL | One table per file in `warehouse/curated` |
| 12 | `40_export.py` prints payloads in two formats | local file read, then stdout | Parquet | stdout, files | The exporter makes no network call |
| 13 | The site build queries the Parquet | DuckDB CLI, in the build | Parquet | HTML pages | The site holds no query the pipeline holds |
| 14 | A reader runs their own SQL | HTTPS GET, then DuckDB WebAssembly in the tab, pull | Parquet | a table in the page | No query reaches a server |

> **Warning.** Step 4 is the subtle one. A session file is not always a page
> load. The first sink wrote one file per server process, and such a file holds
> every page load of that process. The current sink writes one file per page load.
> Both kinds load. Event ids restart at 1 on each page load, so the file name keys
> nothing on its own. The fixtures hold 17 page loads across 4 files.

### 2.1 Runtime topology

The flow above says what happens. This says where it happens.

```mermaid
flowchart LR
  subgraph build[build machine]
    sink[flight sink] -->|"append<br/>JSONL, push"| rawp[(raw Parquet)]
    rawp -.->|"DuckDB SQL<br/>in process"| sqlp[pipeline SQL]
    sqlp -.->|"COPY<br/>in process"| curp[(curated Parquet)]
    curp -->|"copy<br/>build time, push"| bundle[(static bundle)]
  end
  subgraph db[docker, build machine]
    pgdb[(PostgreSQL)]
  end
  subgraph host[GitHub Pages]
    served[(HTML, JS, Parquet)]
  end
  subgraph tab[reader's browser tab]
    wasm[DuckDB WebAssembly] -.->|"in process<br/>Arrow, pull"| page[rendered page]
  end
  curp ==>|"libpq, TCP 55432<br/>rows, push"| pgdb
  bundle ==>|"upload-pages-artifact<br/>HTTPS, push"| served
  served ==>|"HTTPS GET<br/>Parquet, pull"| wasm
```

Notation: [reading the diagrams](architecture.md#reading-the-diagrams).

| Component | Executes on | State it holds | A reader reaches it |
|---|---|---|---|
| flight sink | build machine | session JSONL | no |
| `scripts/recordings.py` | GitHub Actions, once a day | the recording store, in the GitHub Releases | yes, read only |
| `00`-`25` pipeline SQL | build machine | DuckDB file, curated Parquet | no |
| `30_load_postgres.py` | build machine | PostgreSQL | no |
| `40_export.py` | build machine | nothing, it prints | no |
| static bundle | GitHub Pages | HTML, JavaScript, Parquet | yes, read only |
| DuckDB WebAssembly | reader's browser tab | tables in tab memory | yes |
| query box, `/explore` | reader's browser tab | the reader's own SQL | yes |

Two properties follow from that table, and both matter.

No server executes a reader's query. DuckDB compiles to WebAssembly and runs
inside the tab, so a query needs no endpoint and no credentials. Those tables
live in that tab and die with it.

The published Parquet forms the only contract between the two halves. The build
machine writes it, the browser reads it. Neither side shares a process, a
connection or a secret with the other.

`docs/adr/0001-query-the-warehouse-in-the-browser.md` records the sizing that
makes this practical, and the point where it stops being practical.

---

## 3. Object Inventory

Row counts come from the four fixture sessions. Observed ranges come from the
same data, so a wider range is possible in production.

### 3.1 Relations

| Relation | Kind | Rows | Grain |
|---|---|---|---|
| `raw_landed` | view | 1546 | one record |
| `stored_lines` | view | 0, the fixtures need no store | one record of the recording store |
| `fetch_status` | table | 1 | the last copy from the game server that succeeded |
| `raw` | view | 1546 | one record |
| `landed` | view | 1546 | one record |
| `quarantine` | table | 1 | one rejected record |
| `clean` | view | 1545 | one accepted record |
| `sessions` | table | 17 | one page load |
| `beats` | table | 1511 | one heartbeat |
| `pulses` | table | 1515 | one game-state snapshot |
| `events` | table | 3152 | one log entry |
| `alarms` | table | 4 | one watchdog trip |
| `blockers` | table | 4 | one input snapshot at an alarm |
| `errors` | table | 2 | one uncaught exception |
| `spans` | table | 5712 | one frame section in one trace summary |
| `ref_states` | view | 15 | one documented app state |
| `ref_modes` | view | 3 | one documented mode |
| `ref_chars` | view | 5 | one documented character |
| `ref_bosses` | view | 5 | one documented boss |
| `ref_maps` | view | 5 | one documented map |
| `ref_alarm_classes` | view | 3 | one alarm class the game lists |
| `ref_events` | view | 85 | one event type the game lists |
| `ref_origins` | view | 6 | one known request origin |
| `contract_caps` | table | 5 | one cap |
| `contract_required_fields` | table | 23 | one field that a record kind must carry |
| `record_breaks` | table | 1 | one rule that one record breaks |
| `record_flags` | table | 0 | one unknown value in one clean record |
| `unknown_values` | view | 0 | one unknown value, with its record count |

### 3.2 Columns, by unit family

The database carries no unit metadata. The `units` block of
`contracts/flight_log.yml` records the unit of every numeric wire field, with the
crow-archer file that sets it. `tests/test_contract.py` fails when a field has
none. The table below groups the warehouse columns by that unit.

| Unit | Columns | Type | Observed range | Source |
|---|---|---|---|---|
| Epoch milliseconds | `srv`, `wall`, `hello_srv`, `hello_wall`, `bye_srv`, `last_srv`, `prev_srv`, `drained_srv`, `events.timestamp`, `events.arrived_ts` | BIGINT | 1788101912791 to 1788122382071 | Contract `units`. `srv / 1000` reads as 2026-08-30 22:39 UTC |
| Milliseconds since page load | `perf`, `pulses.lastTs` | BIGINT | `perf` 1072 to 17424492 | Contract `units` |
| Milliseconds | `spans.ms`, `spans.ms_max` | DOUBLE | 0.0025 to 6.1 | Contract `units` |
| Seconds of simulation time | `pulses.t`, `blockers.frozen`, `blockers.dashing` | DOUBLE | not measured | Contract `units` |
| Seconds | `duration_s`, `gap_s`, `s_since_previous` | DOUBLE | 0.0 to 17424.0 | The suffix, and a division by 1000 in the SQL |
| Pixels | `blockers.x`, `blockers.y` | DOUBLE | not measured | Contract `units` |
| Count | `beats`, `alarms`, `errors`, `event_count`, `trace_frames`, `spans.frames`, `held_key_count`, `hp`, `kills`, `crows`, `skels`, `soldiers`, `arrows`, `pulses.held`, `beats.raf` | BIGINT or INTEGER | see 3.3 | Contract `units` for wire fields, the SQL for the rest |
| Ordinal | `page_load_seq` | INTEGER | 1 to 6 | Contract invariant `file_opens_with_hello` |
| Ordinal | `events.id`, `spans.event_id` | BIGINT | 1 to 845 | Restarts at 1 on each page load |
| Ratio | `dpr` | DOUBLE | 1 to 1 | Device pixel ratio |

### 3.3 Caps and observed maxima

| Column | Cap | Cap source | Observed max |
|---|---|---|---|
| `beats.event_count` | 400 | `contract_caps` | 32 |
| `alarms.trace_frames` | 120 | `contract_caps` | 120 |
| `spans.frames` | 120 | `contract_caps` | 120 |
| events per `bye` | 100 | `contract_caps` | 1 |
| logger ring capacity | 500 | `contract_caps` | not measurable |
| HTTP body bytes | 1000000 | `contract_caps` | not measurable |

> **Note.** `contract_caps` holds all five caps that `contracts/flight_log.yml`
> declares. No column records the ring's occupancy or the size of a body, so no
> query can test the last two against data.

### 3.4 Observed maximum length, VARCHAR columns

DuckDB VARCHAR declares no length limit. The values below record observed maxima,
not constraints.

| Column | Max length | Example value |
|---|---|---|
| `session_id` | 24 | `2026-08-30T14-58-28-391Z` |
| `client_id` | 32 | `2026-08-30T14-58-28-391Z#1`, or 32 hex digits |
| `href` | 17 | `http://localhost/` |
| `sessions.origin` | 16 | `http://localhost` |
| `ua` | 6 | `Chrome` |
| `errors.msg` | 74 | an uncaught TypeError message |
| `errors.stack` | 518 | a multi-frame stack trace |
| `errors.top_frame` | 31 | `PathScheduler.invalidateThrough` |
| `errors.top_location` | 20 | `pathfinding.ts:67:30` |
| `events.message` | 74 | as `errors.msg` |
| `events.source` | 12 | `recorder` |
| `events.code` | 12 | `uncaught` |
| `quarantine.detail` | 51 | `record precedes the first hello in its session file` |
| `pulses.map` | 6 | `forest` |
| `blockers.snipeKeyName` | 5 | `Shift` |

> **Note.** The sanitizer rewrites `href` and `ua` before the fixtures reach the
> repository. Production values run longer. A live capture takes the other
> route and keeps an origin that `fixtures/reference/origins.csv` lists, so
> `sessions.origin` there can read `https://mrbisonte.github.io` instead.

### 3.5 Enumerated domains

| Column | Members | Nullable |
|---|---|---|
| `kind` | `hello`, `beat`, `alarm`, `err`, `bye` | no |
| `vis` | `visible`, `hidden` | no on beats |
| `state` | 15 members | no |
| `mode` | `brawl`, `waves`, `siege` | no |
| `char` | `archer`, `wizard`, `knight`, `ranger`, `sapper` | no |
| `boss` | `crowking`, `dark_archer`, `dark_knight`, `minotaur`, `commander` | yes |
| `map` | `forest`, `castle`, `maze`, `cavern`, `bastion` | no |
| `alarm_class` | `loop-dead`, `logic-freeze`, `no-frames` | no |
| `trace_level` | `off`, `time`, `ops` | no |
| `span` | `sim`, `tiles`, `fog`, `bodies`, `vignette`, `hud` | no |
| `spans.origin` | `alarm_trace`, `beat_trace` | no |
| `sessions.origin_kind` | `local`, `public`, `masked`, `unlisted` | no |

---

## 4. Entity Relationship Model

No relation declares a constraint. DuckDB enforces none here. The keys below are
the keys the pipeline joins on. Section 4.2 records which ones hold.

```mermaid
erDiagram
    LANDED ||--o| CLEAN : "passes every rule"
    LANDED ||--o| QUARANTINE : "fails a rule"
    CLEAN ||--o| SESSIONS : "kind = hello"
    SESSIONS ||--o{ BEATS : opens
    SESSIONS ||--o{ ALARMS : opens
    SESSIONS ||--o{ ERRORS : opens
    SESSIONS ||--o{ EVENTS : opens
    SESSIONS ||--o{ PULSES : opens
    ALARMS ||--|| BLOCKERS : "same srv"
    ALARMS ||--o{ SPANS : "origin = alarm_trace"
    BEATS ||--o{ SPANS : "origin = beat_trace"

    LANDED {
        bigint record_id UK "one number per record"
        varchar session_id PK "file stem"
        bigint srv PK "arrival, epoch ms"
        varchar kind PK "record kind"
        integer page_load_seq "1 or more"
        varchar client_id "hash of cid, or session_id#seq"
    }
    QUARANTINE {
        varchar session_id PK
        bigint srv PK
        varchar kind PK
        varchar relation "which stage rejected it"
        varchar reason "the rule that failed"
        varchar detail "prose for a human"
    }
    CLEAN {
        bigint record_id UK "one number per record"
        varchar session_id PK
        bigint srv PK
        varchar kind PK
        integer page_load_seq "1 or more"
        varchar client_id
    }
    SESSIONS {
        varchar session_id PK
        integer page_load_seq PK
        varchar client_id UK
        date session_date
        bigint hello_srv "epoch ms"
        bigint bye_srv "epoch ms, null if no bye"
        bigint last_srv "epoch ms"
        varchar href
        varchar origin "scheme, host and port from href"
        varchar origin_kind "enum, 4"
        boolean origin_may_publish "the reference decision"
        varchar ua
        double dpr "ratio"
        varchar build "the game build, NULL before it existed"
        integer notice "the notice version, NULL before it existed"
        bigint beats "count"
        bigint alarms "count"
        bigint errors "count"
        boolean ended_cleanly
        boolean has_native_client_id
        double duration_s "seconds"
    }
    BEATS {
        varchar session_id PK,FK
        integer page_load_seq PK,FK
        bigint srv PK "epoch ms"
        varchar client_id FK
        date session_date
        bigint wall "epoch ms, page clock"
        bigint perf "ms since page load"
        integer raf "unknown origin"
        varchar vis "visible or hidden"
        bigint event_count "count, cap 400"
    }
    PULSES {
        bigint record_id UK "one number per record"
        varchar session_id PK,FK
        integer page_load_seq PK,FK
        bigint srv PK "epoch ms"
        varchar client_id FK
        varchar kind "beat or alarm"
        varchar state "enum, 15"
        varchar mode "enum, 3"
        varchar char "enum, 5"
        varchar map "enum, 5"
        varchar boss "enum, 5, nullable"
        double t "unknown"
        bigint lastTs "unknown"
        boolean live
        integer held "unknown, clamps at 100000"
        bigint hp "count"
        bigint kills "count"
        integer crows "count"
        integer skels "count"
        integer soldiers "count"
        integer arrows "count"
    }
    EVENTS {
        varchar session_id PK,FK
        integer page_load_seq PK,FK
        bigint id PK "restarts at 1 per page load"
        varchar client_id FK
        bigint drained_srv "epoch ms, the record that carried it"
        varchar drained_by "hello, beat, alarm, err or bye"
        varchar level "enum"
        bigint timestamp "epoch ms, page clock"
        bigint arrived_ts "epoch ms, the same moment on the server clock"
        varchar source "who logged it"
        varchar message "max 74 observed"
        varchar code "nullable"
    }
    ALARMS {
        varchar session_id PK,FK
        integer page_load_seq PK,FK
        bigint srv PK "epoch ms"
        varchar client_id FK
        bigint wall "epoch ms"
        bigint perf "ms since page load"
        varchar class "enum, 3"
        varchar trace_level "enum, 3"
        integer trace_frames "count, cap 120"
    }
    BLOCKERS {
        varchar session_id PK,FK
        integer page_load_seq PK,FK
        bigint srv PK,FK "epoch ms"
        varchar client_id FK
        varchar class "enum, 3"
        double frozen "unknown"
        double dashing "unknown"
        boolean charging
        boolean buried
        boolean snipeKeyHeld
        varchar snipeKeyName "max 5 observed"
        bigint held_key_count "count"
        double x "unknown"
        double y "unknown"
    }
    ERRORS {
        varchar session_id PK,FK
        integer page_load_seq PK,FK
        bigint srv PK "epoch ms"
        varchar client_id FK
        bigint wall "epoch ms"
        varchar msg "max 74 observed"
        varchar stack "max 518 observed"
        varchar top_frame "parsed from stack"
        varchar top_location "parsed from stack"
    }
    SPANS {
        varchar session_id FK
        integer page_load_seq FK
        bigint srv "epoch ms"
        varchar client_id FK
        varchar origin "alarm_trace or beat_trace"
        bigint event_id "events.id, NULL on alarm rows"
        varchar span "enum, 6, in run order"
        double ms "milliseconds, mean"
        double ms_max "milliseconds, worst frame"
        bigint frames "count, cap 120"
    }
```

> **Note.** `PK,FK` marks a column that belongs to the primary key and also
> references `sessions`. Mermaid 10 and 11 both parse the comma form.

### 4.1 Cardinality notes

| Pair | Cardinality | Reason |
|---|---|---|
| `sessions` to `beats` | 1 to many | 17 page loads carry 1511 beats |
| `sessions` to `pulses` | 1 to many | Both `beat` and `alarm` carry a pulse. 1511 plus 4 equals 1515 |
| `alarms` to `blockers` | 1 to 1 | Every alarm carries exactly one blocker snapshot |
| `alarms` to `spans` | 1 to 6 | One trace, six frame sections. 4 alarms yield 24 rows |
| `beats` to `spans` | 1 to 0, 6 or 12 | A beat yields spans only when the tracer drained a summary |
| `landed` to `clean` | 1 to 0 or 1 | 1545 of 1546 records pass |
| `landed` to `quarantine` | 1 to 0 or 1 | 1 of 1546 records fails |

### 4.2 Key verification

Each candidate key below ran a `count(*)` against a `count(DISTINCT ...)`.

| Relation | Candidate key | Rows | Distinct | Holds |
|---|---|---|---|---|
| `clean` | `session_id`, `srv`, `kind` | 1545 | 1545 | yes |
| `sessions` | `session_id`, `page_load_seq` | 17 | 17 | yes |
| `beats` | `session_id`, `page_load_seq`, `srv` | 1511 | 1511 | yes |
| `pulses` | `session_id`, `page_load_seq`, `srv` | 1515 | 1515 | yes |
| `events` | `session_id`, `page_load_seq`, `id` | 3152 | 3152 | yes |
| `alarms` | `session_id`, `page_load_seq`, `srv` | 4 | 4 | yes |
| `blockers` | `session_id`, `page_load_seq`, `srv` | 4 | 4 | yes |
| `errors` | `session_id`, `page_load_seq`, `srv` | 2 | 2 | yes |
| `spans` | `session_id`, `page_load_seq`, `srv`, `origin`, `event_id`, `span` | 5712 | 5712 | yes |

> **Note.** One beat can drain two trace summaries, and three beats did. At
> `srv = 1788102057802` the `hud` section appears twice, with `ms_max` 0.4 and
> 0.2, from events 24 and 25. `event_id` keeps the two apart. An alarm carries
> one trace and no event, so its rows leave `event_id` NULL and `srv` keys them.

### 4.3 Slowly changing dimensions

Five gold dimensions, all Type 2. Each one passes one test: did the value
decide something that a reader may later need to reproduce?

| Dimension | Type | Why |
|---|---|---|
| `dim_character` | 2 | A run reads as "archer, starting character". Rewrite that line and the run reads differently |
| `dim_boss` | 2 | Same argument. An encounter carries the boss description of its day |
| `dim_map` | 2 | Same argument. A run names the maps it visited |
| `dim_contract_cap` | 2 | A record sits in quarantine because a cap said so. Move the cap and the decision stops being reproducible |
| `dim_app_state` | 2 | `is_run_state` decides which pulses are play and which are a pause. `run_pulse` joins the version in force when each pulse arrived, so a reclassification changes only the runs after it |

`dim_character`, `dim_boss` and `dim_map` share one table, `dim_member`, because
each holds a key and a description. The dimension name is a column. Each keeps its own
current-version table, so a metric view joins `dim_character` and never a
filter. `reference_history` publishes every version of all three.
`app_state_history` publishes every version of a run state, in its own file
because a state carries two flags and a member carries a description.
`reference_governance` counts all of them per dimension.

Modes fail the test, so they have no gold dimension. Nothing published names a
mode, and `ref_modes` serves the contract check.

**What `valid_from` means here.** It is valid time, declared in the file that
holds the value. A rebuild from an empty warehouse shows the same history. A
member dates from the first crow-archer `master` commit whose `src/` names it. A
cap dates from the commit that declared it in `contracts/flight_log.yml`. ADR
0003 records why the two sources differ.

Every member predates every fact, so an as-of join against a fact's own
timestamp resolves. `run_pulse` joins `dim_app_state` that way. Characters and
bosses still reach a fact through the current version in `dim_character` and
`dim_boss`.

**Verified.** Two builds from an empty warehouse produce the same fifteen members,
fifteen run states and five caps, each at version 1.
`tests/test_versioned_dimensions.py` declares a second history in a copy of the
tree. It pins a changed description, a withdrawn member, a new member, and an
untouched member that stays at one row.

The same module reclassifies `talents` twice. Dated after the last fact, the
change moves no run. Dated before the first fact, it turns the time in `talents`
from a pause into play.
`tests/test_gold.py` finds exactly one version in force for every run and every
boss encounter.

---

---

## 5. One Record, End to End

Five records, each traced from the wire to a curated view. Together they cover
the five record kinds and both outcomes of the contract check.

### 5.1 A `hello` opens a page load

```json
{"kind":"hello","wall":1788101911786,"href":"http://localhost/","ua":"Chrome","dpr":1,"srv":1788101911788}
```

| Stage | Result |
|---|---|
| `raw` | The same fields, plus `session_id` from the file name |
| `landed` | `page_load_seq` becomes 1. `client_id` becomes `2026-08-30T14-58-28-391Z#1`. `has_native_client_id` becomes false |
| `clean` | Passes. `hello` requires `wall`, `href`, `ua` and `dpr`, and all four arrived |
| `sessions` | One row. `hello_srv` 1788101911788, `bye_srv` 1788102120912, `beats` 209, `alarms` 1, `errors` 1, `ended_cleanly` true, `duration_s` 209.1 |
| `session_summary` | The page load, with how it ended |

The wire carries no session identifier. The file name supplies it. The `#1`
suffix exists because this recorder build sends no `cid`.

### 5.2 A `beat` fans out into four relations

```json
{"kind":"beat","wall":1788101912790,"perf":1901,"raf":5,"vis":"visible",
 "pulse":{"state":"menu","mode":"brawl","map":"forest","char":"archer","t":0,
          "lastTs":1366,"live":true,"held":0,"hp":9,"kills":0,"crows":0,
          "skels":0,"soldiers":0,"arrows":0,"boss":null},
 "events":[{"id":1,"level":"info","timestamp":1788101912236,"source":"recorder","message":"tab visible"},
           {"id":2,"level":"info","timestamp":1788101912292,"source":"recorder","message":"flight recorder on"}],
 "srv":1788101912791}
```

| Stage | Result |
|---|---|
| `clean` | One row. `pulse` stays a STRUCT, `events` stays a LIST |
| `beats` | One row. `srv` 1788101912791, `perf` 1901, `raf` 5, `vis` visible, `event_count` 2 |
| `pulses` | One row. `state` menu, `char` archer, `hp` 9, `kills` 0 |
| `events` | Two rows. Ids 1 and 2, both `drained_by` beat |
| `spans` | No rows. This beat carried no trace summary |
| `loss_accounting` | 3152 events received, 0 lost, peak 32 against the 400 cap, 8 percent |

One wire record becomes four relational rows. That fan-out is the reason the
entity tables exist. `clean` alone would force every consumer to unnest.

> **Warning.** `perf` reads 1901 and `raf` reads 5. The two do not share an
> origin. Across the fixtures `perf` reaches 17424492 while `raf` stops at 58970.
> A consumer that subtracts one from the other gets a meaningless number.

### 5.3 An `alarm` carries a trace

```json
{"kind":"alarm","class":"logic-freeze","wall":1788102043292,"perf":132403,
 "pulse":{"state":"playing","held":99877,"hp":9,"crows":9},
 "blockers":{"frozen":0,"charging":false,"dashing":0,"buried":false,
             "snipeKeyHeld":false,"snipeKeyName":"Shift","heldKeys":[],"x":80,"y":528},
 "trace":{"level":"time","frames":119,
          "spans":{"sim":{"ms":0.00672,"msMax":0.1},
                   "tiles":{"ms":0.13697,"msMax":0.7},
                   "hud":{"ms":0.16220,"msMax":3.9}}},
 "srv":1788102043293}
```

| Stage | Result |
|---|---|
| `alarms` | One row. `class` logic-freeze, `trace_level` time, `trace_frames` 119 |
| `blockers` | One row, same `srv`. Every numeric blocker reads 0 |
| `pulses` | One row, `kind` alarm |
| `spans` | Six rows, `origin` alarm_trace. `hud` 0.1622 ms mean, 3.9 ms worst |
| `alarms_by_class` | The alarm, joined to its blockers and its pulse |
| `incident_timeline` | 105.09 seconds after the error in 5.4 |

The watchdog fired while the render loop still ran under 4 ms. The frame times
say the renderer stayed healthy. The alarm class says the game logic did not.

### 5.4 An `err` records an uncaught exception

```json
{"kind":"err","wall":1788101938201,
 "msg":"Uncaught Error: flight-recorder self-test",
 "stack":"Error: flight-recorder self-test\n    at <anonymous>:1:27",
 "events":[{"id":6,"level":"error","timestamp":1788101938201,"source":"window",
            "message":"Uncaught Error: flight-recorder self-test","code":"uncaught"}],
 "srv":1788101938203}
```

| Stage | Result |
|---|---|
| `errors` | One row. `top_frame` and `top_location` parse out of `stack` |
| `events` | One row. Id 6, `drained_by` err, `code` uncaught |
| `error_report` | The error, ordered by `srv` |
| `incident_timeline` | The first incident of that page load |

The gap between `wall` 1788101938201 and `srv` 1788101938203 is 2 milliseconds.
That is the transit time from the page to the sink.

### 5.5 A `bye` arrives before any `hello`

```json
{"kind":"bye","wall":1788104384031,"events":[],"srv":1788104384032}
```

| Stage | Result |
|---|---|
| `landed` | `page_load_seq` becomes 0. No `hello` preceded this record in its file |
| `quarantine` | One row. `reason` `orphan_record_no_hello` |
| `clean` | Absent. `clean` excludes every quarantined record |
| `contract_reconciliation` | 1545 clean plus 1 quarantined equals 1546 landed |

The pipeline drops nothing. The record survives with a reason attached, and the counts
still add up. That is the point of the quarantine relation.

---

## 6. Open Questions and Risks

| ID | Question or risk | Owner | Status |
|---|---|---|---|
| 1 | `spans` had no primary key. It carries `event_id` now, and `tests/test_gold.py` pins the key | pipeline | Closed |
| 2 | `logger_ring_capacity` and `sink_body_bytes` never reached `contract_caps`. Commit `25f3e85` carries all five caps, and `tests/test_contract.py` takes its cases from the YAML | pipeline | Closed |
| 3 | `contracts/flight_log.yml` recorded no units. Its `units` block now covers every numeric wire field, and a test fails on a field without one | contract | Closed |
| 4 | `beats.raf` disagreed with `perf`. The recorder source shows `raf` counts animation frames, and `perf` reads a clock in milliseconds | crow-archer | Closed |
| 5 | `pulses.t`, `pulses.lastTs` and `pulses.held` had no documented unit. The `Pulse` type in the recorder documents all three | crow-archer | Closed |
| 6 | `blockers.frozen`, `blockers.dashing`, `blockers.x` and `blockers.y` have no documented unit. The contract reads them from the game code: two timers that count down by `dt`, and the player position. crow-archer documents none of the four | crow-archer | Open, external |
| 7 | `blockers.frozen` and `blockers.dashing` read 0 in every fixture row | fixtures | Open, no evidence |
| 8 | Observed ranges come from 3 sessions. A wider range is likely | fixtures | Accepted |
| 9 | `dim_app_state` was Type 1, so reclassifying `is_run_state` rewrote `fact_run.sim_active_s` for every past run. It is Type 2 now, and `run_pulse` joins the version in force when each pulse arrived. ADR 0004 | pipeline | Closed |
| 10 | `may_publish` governed `sessions.origin` and nothing else, so a withheld origin inside `errors.msg` reached the site. The live sanitizer now masks a withheld origin in every string except `href`, and `tests/test_live_path.py` searches every published value for one | pipeline | Closed |
| 11 | A capture from `https://mrbisonte.github.io` was missing. PR #15 added one, recorded through the Fly sink with `?rec=1` | crow-archer | Closed |

---

## Appendix A. Glossary

| Term | Definition |
|---|---|
| Cap | A maximum the contract declares, such as 400 events per beat |
| Clean | The relation holding every record that passed the contract |
| Contract | `contracts/flight_log.yml`, the enums, caps and required fields |
| Curated view | A view in `20_curated.sql`. Every business number lives here |
| Landed | The relation holding every record read from the raw Parquet |
| Page load | One `hello` and everything after it, until the next `hello` |
| Pulse | A snapshot of game state, carried by a beat or an alarm |
| Quarantine | The relation holding every record that failed the contract |
| Session file | One JSONL file from the sink. One server process in the old format, one page load in the current one |
| Span | One section of the render frame, such as `sim` or `hud` |
| `srv` | The arrival timestamp the sink writes. The one clock the page cannot set |
| Trace summary | Per-span frame timings over a window of up to 120 frames |
| `wall` | The page clock, `Date.now()` when the recorder built the record |
