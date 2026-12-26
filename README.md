# flightdeck

A medallion pipeline over telemetry from a real browser game.

```
   JSONL  -->  Parquet  -->  typed model  -->  curated views  -->  PostgreSQL
   raw log     partitioned   under a         analytics           and exporters
                             contract
```

The telemetry comes from the flight recorder in
[crow-archer](https://github.com/MrBisonte/crow-archer). The four sessions in
`fixtures/raw/` hold 1546 records of real play. Two sessions contain alarms and
an uncaught error. One is clean. The fourth came from the published build
rather than a dev server, so the data carries two origins and the pages can
compare them.

Read [docs/architecture.md](docs/architecture.md) for the full picture. Read
[docs/defect-log.md](docs/defect-log.md) for what broke on the way there.

## Quickstart

You need three things:

| Tool | Version |
|---|---|
| `duckdb` on PATH | 1.0 or newer |
| Python | 3.9 or newer |
| A bash shell | any |

Docker is optional. The load step works without it.

```bash
git clone https://github.com/MrBisonte/flightdeck && cd flightdeck
```

```bash
pip install -r requirements.txt && ./demo.sh
```

That command runs every step and prints the answers. It takes 3 to 5 seconds
from cold.

Run one step at a time with a step name:

```bash
./demo.sh curated
```

Steps: `check`, `raw`, `typed`, `curated`, `gold`, `publish`, `load`,
`export`. `build` runs the five steps that write the warehouse.

To build with the runs that players published, copy the public store first:

```bash
python scripts/recordings.py pull warehouse/store && ./demo.sh build
```

[docs/recordings.md](docs/recordings.md) says where those runs come from, what the
store keeps of them, and how to delete one.

## The idea

A page can report the wrong time. A page cannot change when its data arrived.

```
   wall, perf, timestamp  -->  written by the page   -->  claims
   srv                    -->  written by the server -->  fact
```

The pipeline partitions and orders on `srv`. It treats the other three clocks as
claims to check.

That one decision separates a page that went quiet from a page that was wrong.
It is how the pipeline sorts 20 stalls in a background tab from the 1 stall
that nothing explains.

## What it answers

| View | Question |
|---|---|
| `session_summary` | What happened in each page load? How did it end? |
| `clock_skew` | Does the page clock agree with the server clock? |
| `gap_explained` | When did the page stop? Why? |
| `incident_timeline` | How long after a crash did the watchdog notice? |
| `frame_time_by_span` | What is p50 and p95 per frame section? |
| `loss_accounting` | How much telemetry did the system lose? |
| `dimension_coverage` | Which documented values did nobody play? |
| `quarantine` | Which records failed the contract, and why? |
| `unknown_values` | Which values did the game send that the contract does not know? |
| `sessions` | Which deployment did each page load come from? |
| `fact_run` | What happened in one run, at the run grain rather than the page load? |
| `character_usage` | Which characters do players pick, and how many kills do they get? |
| `reference_history` | What did the playbook say about this character, boss or map before, and when did it change? |
| `reference_governance` | How much of the reference data is under version control, per dimension? |
| `run_pulse` | What did a run look like, second by second? |
| `run_scorecard` | Who scored most, and how fast? |
| `run_kill_events` | When did each kill land, to the millisecond? |
| `kill_bursts` | How many kills landed in one hit? |
| `kill_streaks` | How many kills chained inside a second? |
| `kill_reconciliation` | Does the HUD counter agree with the crow kills in the event ring? |
| `run_funnel` | How far did each run get? |
| `character_combat` | How does each character fight? |
| `home_facts` | What does the whole warehouse hold, in one row? |
| `refused_by_reason` | How many records did each contract rule refuse? |
| `fact_stage` | What happened on each map of a run, and how did the player leave it? |
| `stage_progress` | How many runs reached each map, and how did they end there? |
| `hero_actions` | Which weapons and abilities did each character use, and which does the log not show? |
| `run_replay` | What happened in one run, on one time axis? |
| `kill_group_summary` | How many kills came in bursts and streaks, per character? |
| `kill_group_sizes` | How big were the bursts and the streaks? |
| `build_summary` | What did each game version do: play, deaths, bosses, errors, alarms? |
| `build_hero_balance` | How strong is each character in each game version? |
| `build_incidents` | Which errors and alarms did each game version have? |

## Layout

| Path | Content |
|---|---|
| `contracts/flight_log.yml` | The data contract: enums, caps, required fields |
| `contracts/wire_schema.jsonl` | One full record of each kind. A test checks that the raw layer names every field in it |
| `fixtures/raw/` | Four real sessions, sanitized |
| `fixtures/reference/` | The documented domain as CSV, the second source, plus the origins a capture may keep |
| `pipeline/` | The seven pipeline steps, in order |
| `scripts/recordings.py` | Copies recordings from the game server, and deletes one by its code |
| `scripts/` | The sanitizer, the schema comparison with the game, a credential scan, an STE doc check |
| `web/` | The site over the curated Parquet |
| `docs/architecture.md` | End to end, data flows, ownership |
| `docs/hlad.md` | The relational model: objects, units, keys, runtime topology, worked records |
| `docs/adr/` | One file per decision that would otherwise need re-arguing |
| `docs/recordings.md` | The store of published recordings: format, commands, setup |
| `docs/runbook-export.md` | Human setup for sending telemetry to a backend |
| `docs/defect-log.md` | Every defect found while building this, and its fix |
| `demo.sh` | Every step, one command |
| `ROADMAP.md` | The experiments, their decision dates, and the open cleanup |

## The site

https://mrbisonte.github.io/flightdeck/ shows the curated Parquet. A push to `main`
rebuilds it. A daily run at 05:00 UTC copies new recordings and rebuilds it too.

| Page | Answers |
|---|---|
| Home | What is this, and what did it catch? |
| Play | What happened in the runs, the fights and on the maps? |
| Trust | Which records did it refuse, and what do the clocks and silences say? |
| Tuning | How does each game version play? |
| Explore | What does your own SQL say? It runs in the browser, with no server |

Every number is the result of a query, and the page shows that query under the
number. The build runs the queries and writes plain HTML, so a page is complete with
JavaScript off.

```bash
./demo.sh build
cd web && npm ci && npm run dev
```

[web/README.md](web/README.md) says how a page is built, and which rules a test enforces.

| Decision | Reason |
|---|---|
| [ADR 0001](docs/adr/0001-query-the-warehouse-in-the-browser.md) | Why the reader's SQL runs in the browser |
| [ADR 0002](docs/adr/0002-version-the-reference-dimensions.md) | Why two dimensions keep their history and the others do not |
| [ADR 0003](docs/adr/0003-declare-valid-time-in-the-reference-files.md) | Where the dates in that history come from |
| [ADR 0004](docs/adr/0004-join-run-states-as-of.md) | Why run states keep a history too |
| [ADR 0005](docs/adr/0005-build-the-site-with-astro.md) | Why the build writes the numbers, and Astro replaced Observable Framework |

## Three rules this repository follows

| Rule | Result |
|---|---|
| **Drop nothing** | A bad record moves to `quarantine` with a reason. The counts reconcile |
| **Make no network calls in the pipeline** | A build reads local files. The exporter prints its payloads and exits. Only `scripts/recordings.py` and `scripts/check_game_schema.py` use the network |
| **Claim only what runs** | Snowflake stays a documented path. The pipeline needs no external service |

## License

MIT. See [LICENSE](LICENSE).
