# How the system works

The topology, the data flows, and the process, end to end.

Every step on this page runs today. Use `./demo.sh` to run all of them.

## Words used on this page

One word has one meaning.

| Word | Meaning |
|---|---|
| **record** | One JSON object. One line in a log file |
| **page load** | One browser page, from open to close |
| **session file** | One file the sink writes. An old file holds one server process. A current file holds one page load |
| **layer** | One stage of the pipeline: raw, typed, or curated |
| **relation** | One table or one view |
| **clock** | One source of time. The system has four |

## Reading the diagrams

Every diagram in this repository uses the same notation. The line says how far
the data travels. The label says what carries it.

| Line | What it means |
|---|---|
| Thick | A network protocol carries the data |
| Solid | The data crosses a process boundary through a file |
| Dotted | The data never leaves the process |

Each label reads on two lines. The transport comes first, then the payload
format and the side that starts the exchange. `HTTPS POST` above
`Parquet, pull` says the reader opens the connection and asks for Parquet.

A diagram that carries no transport, such as the quarantine decision below,
uses plain arrows and no labels.

## The system in one picture

```mermaid
flowchart LR
  subgraph A["1. BROWSER, dev build only"]
    game["game loop"]
    ring["log ring<br/>500 entries"]
    rec["flight recorder"]
    game -.->|"in process<br/>call"| ring
    ring -.->|"in process<br/>call"| rec
    game -.->|"in process<br/>pulse, 1 per second"| rec
  end

  subgraph B["2. DEV SERVER"]
    sink["flight sink<br/>POST /__flight"]
    log[("session file<br/>one JSON object per line")]
    sink -->|"append<br/>JSONL, stamps srv"| log
  end

  subgraph C["3. PIPELINE, this repository"]
    raw[("RAW<br/>Parquet, partitioned")]
    typed[("TYPED<br/>8 relations + quarantine")]
    cur[("CURATED<br/>13 views")]
    gold[("GOLD<br/>dimensions and facts,<br/>at the run grain")]
    pub[("PUBLISHED<br/>Parquet, ZSTD")]
    raw -.->|"DuckDB SQL<br/>in process"| typed
    typed -.->|"DuckDB SQL<br/>in process"| cur
    cur -.->|"DuckDB SQL<br/>in process"| gold
    cur -.->|"COPY<br/>in process"| pub
    gold -.->|"COPY<br/>in process"| pub
  end

  subgraph D["4. CONSUMERS"]
    pg[("PostgreSQL")]
    ph["exporters<br/>dry run"]
    site["static site<br/>queries in the browser"]
  end

  rec ==>|"HTTP POST, fetch<br/>beat, push"| sink
  rec ==>|"HTTP POST, sendBeacon<br/>alarm, err, bye, push"| sink
  log -->|"read_ndjson_objects<br/>JSONL, pull"| raw
  ref[("reference CSV")] -->|"read_csv<br/>CSV, pull"| typed
  pub ==>|"libpq, TCP 55432<br/>rows, push"| pg
  pub -->|"read_parquet, stdout<br/>OTLP and CloudEvents, pull"| ph
  pub -->|"copy at build time<br/>Parquet, push"| site
```

Notation: [reading the diagrams](#reading-the-diagrams).

- A beat uses `fetch`.
- An alarm, an error, and a goodbye use `sendBeacon`.
- The browser completes a `sendBeacon` call during page unload.
- Therefore the system receives the last record, written as the page dies.

## Who owns what

Each stage has one owner. Data moves in one direction only.

```
   RECORD  --->  STAMP  --->  STRUCTURE  --->  READ
  recorder       sink          pipeline       consumers
```

| Stage | Owner | Responsibility |
|---|---|---|
| Record | Recorder, in the browser | Choose what to send. Choose when |
| Stamp | Sink, in the dev server | Add the arrival time. Append the file |
| Structure | Pipeline, this repository | Type the data. Apply the contract |
| Read | PostgreSQL, the exporters, the site | Read only. Never write back |

The sink is the only writer of a session file and no consumer writes back, so
nothing downstream can change what the recorder sent.

## The four clocks

This idea carries the whole design.

Each record holds up to four clocks.

| Clock | Written by | Trust it? |
|---|---|---|
| `wall` | The page | **No.** A slow page reports a wrong time |
| `perf` | The page | **No.** It counts from that page load only |
| `timestamp` | The page | **No.** Same reason |
| `srv` | The server | **YES.** The page cannot change it |

The pipeline partitions and orders on `srv`, then compares the other three
clocks against it.

```
    page says     "the time is 14:58:31.194"
                            |
                            |  compare
                            v
    server saw    "it arrived at 14:58:31.203"     difference = 9 ms
```

### Question 1: do the clocks agree?

| Measure | Value |
|---|---|
| Records compared | 1545 |
| Smallest difference | 0 ms |
| Largest difference | 593 ms |
| Mean difference | 89.32 ms |

That mean hides the finding, so split it by where the page came from.

| Origin | Beats | Smallest | Mean | Largest |
|---|---|---|---|---|
| `http://localhost` | 1226 | 0 ms | 0.91 ms | 9 ms |
| `https://mrbisonte.github.io` | 285 | 473 ms | 478.07 ms | 571 ms |

On one machine the clocks agree to single milliseconds. From the published
build they differ by about half a second, every time, with little spread. The
difference is arrival minus the page clock. It holds the network hop and any
time a record waited in the recorder's batch. This data cannot separate the
two.

The point is not the number. It is that one column tells you which deployment a
record came from, so a mean over both is a question rather than an answer.

### Question 2: when did the page stop, and why?

A gap is a pause longer than three beats between two `srv` values. The pipeline
joins each gap to the tab visibility at that moment.

| Cause | Gaps | Longest |
|---|---|---|
| Background tab. The browser slowed the timer | 20 | 60.0s |
| Tab hidden, another length. A machine that sleeps gives the longest | 4 | 17364.8s |
| Between two page loads: a goodbye, then a hello | 0 | |
| **Tab visible, and the page stopped without a goodbye** | **1** | **472.2s** |
| **Tab visible on both sides** | **0** | |

```
   20 gaps of ~60s while hidden   ->  normal browser behaviour
    4 other gaps while hidden     ->  a slow timer, or the machine slept
    1 page with no goodbye        ->  it closed or it hung: investigate this one
    0 gaps while VISIBLE          ->  investigate each one
```

## A session file is not always a page load

The first sink created one file per server process, and every page load appended
to that same file. The diagram shows that case. The current sink creates one file
per page load. The pipeline loads both.

```mermaid
flowchart LR
  f[("one session file")]
  f --> p1["page load 1<br/>hello ... bye"]
  f --> p2["page load 2<br/>hello ... bye"]
  f --> p3["page load 3<br/>hello ... no bye"]
```

The four fixture files hold **17** page loads. Log event ids restart at 1 on
each page load. Therefore the file name identifies nothing useful.

The pipeline builds the real key in two ways:

| Wire format | Key source | Field `has_native_client_id` |
|---|---|---|
| New | A hash of `cid`, which the recorder mints. The `cid` stays in the raw layer | `true` |
| Old | Count of `hello` records in the file | `false` |

The fixtures use the old format and live captures use the new one. The pipeline
reads both, which `tests/test_schema_evolution.py` proves.

## What happens to a bad record

```mermaid
flowchart LR
  landed[("landed<br/>1546")] --> check{"meets the<br/>contract?"}
  check -->|yes| clean[("clean<br/>1545")]
  check -->|"no + reason"| quar[("quarantine<br/>1")]
  clean --> out["8 relations"]
  quar --> out2["shipped with<br/>the curated layer"]
```

The pipeline drops nothing. A bad record moves to `quarantine`, and each row
there carries the reason. A record with a value the contract does not know is not
broken. It stays in every number, and `unknown_values` names the value.

The counts must reconcile:

```
   clean 1545  +  quarantined 1  =  landed 1546      reconciles = true
```

CI fails the build when this equation breaks.

Quarantine ships with the curated data, because a consumer who cannot see what
the pipeline held back cannot judge the answer.

### The one real quarantine row

| Field | Value |
|---|---|
| Reason | `orphan_record_no_hello` |
| Record | A `bye` |
| Cause | The page outlived the dev server |

The dev server restarted and the sink opened a new file. The old page sent its
goodbye into that new file, which never saw the matching `hello`.

## Where the frame times come from

Two sources supply frame times, and the difference matters.

| Source | Rows | Shape | Use |
|---|---|---|---|
| `alarm.trace.spans` | 24 | Typed already | Read directly |
| Trace summary in a beat | 5688 | Text | Percentiles |

The fixture set holds four alarms. Four samples cannot support a p95.

The recorder also writes a trace summary to the log ring once per second. That
summary reaches the pipeline as text:

```
sim        0.05ms   max 0.70     0 fill    0 img   0.00Mpx
```

The pipeline parses these lines.

```
   948 summaries  x  6 sections  =  5688 measurements
```

The percentile views print the sample count beside each number.

## Loss accounting

The recorder protects itself in three ways.

| Guard | Limit |
|---|---|
| Log ring capacity | 500 entries |
| Events per beat | 400 |
| Events on goodbye | 100 |

The pipeline checks for loss in two independent ways.

1. Read the `dropped` counter that the recorder reports.
2. Find gaps in the event id sequence.

The second check is the stronger one. The source assigns each event id and the
ids run without gaps inside one page load, so a missing id proves a loss.

| Measure | Value |
|---|---|
| Events received | 3152 |
| Events lost | **0** |
| Peak events in one beat | 32 |
| Cap | 400 |
| Headroom used | 8% |

The ring never came close to its limit, and the mechanism makes that checkable.

## One curated layer, three consumers

```
                        +--> PostgreSQL, relational tables
   curated Parquet  ----+--> exporters, OTLP and CloudEvents
                        +--> the site, queried in the browser
```

Each consumer reads the same Parquet files. None reads the DuckDB database or
the raw log, so a fourth consumer needs a reader only.

## Lineage: one log file to one database table

```mermaid
flowchart LR
  jsonl[("session file")] -->|sanitize| fix[("fixtures/raw")]
  fix -->|00_raw| rawp[("warehouse/raw<br/>session_date / session_id")]
  srv[("game server")] ==>|recordings.py fetch| store[("recording store")]
  store -->|00_raw| rawp
  ref[("fixtures/reference")] --> typed
  rawp -.->|10_typed| typed[("sessions, beats, pulses,<br/>events, alarms, blockers,<br/>errors, spans")]
  typed -.->|20_curated| cur["13 views"]
  cur -.->|21 to 24_gold| gold["dimensions and facts"]
  gold -->|25_publish| cparq[("warehouse/curated")]
  cparq ==>|30_load_postgres| pg[("postgres<br/>curated.*")]
  cparq -->|40_export| ph["OTLP, CloudEvents"]
  cparq -->|web build| web["site pages"]
```

Notation: [reading the diagrams](#reading-the-diagrams). Each label names the
code that moves the data. This table names the mechanism it uses.

| Edge | Mechanism |
|---|---|
| session file to `fixtures/raw` | `sanitize_flightlog.py` reads and writes local files. No network |
| `fixtures/raw` to `warehouse/raw` | DuckDB `read_ndjson_objects`, then `COPY` to Parquet, in one process |
| game server to the recording store | `scripts/recordings.py`, HTTPS from the server and the `gh` command to the GitHub Releases. The one step that uses the network. See [recordings.md](recordings.md) |
| recording store to `warehouse/raw` | DuckDB `read_parquet` on a local copy, when there is one |
| `fixtures/reference` to the entities | DuckDB `read_csv`, in the same process |
| raw to entities to views to gold | DuckDB SQL over one database file. Nothing crosses a socket |
| gold to `warehouse/curated` | `COPY` to local disk, Parquet, ZSTD |
| `warehouse/curated` to postgres | The DuckDB postgres extension, `ATTACH (TYPE POSTGRES)`, libpq over TCP 55432 |
| `warehouse/curated` to the exporters | Python reads the Parquet and prints to stdout. No network call |
| `warehouse/curated` to the site pages | The web build queries the files with the DuckDB CLI, writes the numbers into the HTML, and copies the files beside the pages |

The postgres edge is the one conditional edge. `30_load_postgres.py` falls back
to a local DuckDB file when Docker does not answer, and that fallback crosses
no socket.

## The process, step by step

| Step | Command | Time |
|---|---|---|
| 1 | `./demo.sh check` | Verify the fixtures. Run the tests |
| 2 | `./demo.sh raw` | Land the Parquet |
| 3 | `./demo.sh typed` | Apply the contract |
| 4 | `./demo.sh curated` | Build the views |
| 5 | `./demo.sh gold` | Build the dimensions and facts |
| 6 | `./demo.sh publish` | Write the curated Parquet |
| 7 | `./demo.sh load` | Load PostgreSQL |
| 8 | `./demo.sh export` | Print the export payloads |

Use `./demo.sh` to run all eight steps. The full run takes 3 to 5 seconds.

Use `./demo.sh build` to run steps 2 to 6, the ones that write the warehouse.

## The two safety behaviours

### Live capture

```
   ./demo.sh --live DIR    reads every session file in DIR
   ./demo.sh               reads the fixtures
   ./demo.sh build         reads the fixtures, plus warehouse/store when it is there
```

Remove the flag to return to the fixtures. The live path creates no extra
state, so nothing needs a reset.

### Docker is down

The load step tests the Docker daemon first.

| Daemon | Target | Message |
|---|---|---|
| Up | PostgreSQL, port 55432 | Normal output |
| Down | Local target, same schema | A capitalised warning |

The real load writes every published relation into schema `curated`, one
table per Parquet file.

A silent fallback would mislead a reader of the output, so the fallback announces itself.

## What the fixtures hold

| Session | Records | beat | hello | bye | alarm | err |
|---|---|---|---|---|---|---|
| A | 282 | 269 | 6 | 5 | 1 | 1 |
| B | 640 | 626 | 6 | 4 | 3 | 1 |
| C | 338 | 331 | 4 | 3 | 0 | 0 |
| D | 286 | 285 | 1 | 0 | 0 | 0 |
| **Total** | **1546** | **1511** | **17** | **12** | **4** | **2** |

Alarm classes: 2 `loop-dead`, 1 `logic-freeze`, 1 `no-frames`.

The two error records differ:

| Error | Type |
|---|---|
| `Uncaught TypeError ... reading 'length'` | A real crash |
| `Uncaught Error: flight-recorder self-test` | A deliberate test |

The self-test record stays in the fixture, because removing it would
misrepresent the session.

### The crash, as the data shows it

```
   17:14:01.594   err     Uncaught TypeError, PathScheduler.invalidateThrough
                            |
                            |  1.323 seconds
                            v
   17:14:02.917   alarm   loop-dead
```

Two different code paths wrote those two records. The exception stopped the
frame loop and the watchdog then raised the alarm, so the interval is the time
to detection.

Use the `incident_timeline` view to see this.

## Related pages

| Page | Content |
|---|---|
| [SANITIZATION.md](../fixtures/SANITIZATION.md) | The two fields changed before commit |
| [reference/README.md](../fixtures/reference/README.md) | The second data source |
| [evidence-matrix.md](evidence-matrix.md) | Claims, evidence, and known gaps |
| [hlad.md](hlad.md) | The relational model, units, keys, and five worked records |
| [recordings.md](recordings.md) | The store of published recordings: format, commands, setup |
| [runbook-export.md](runbook-export.md) | Human setup for the export workflow |
| [flight_log.yml](../contracts/flight_log.yml) | The contract itself |
