# flightdeck

[![CI](https://github.com/MrBisonte/flightdeck/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/MrBisonte/flightdeck/actions/workflows/ci.yml?query=branch%3Amain)

A data pipeline over recordings of real play from the browser game [crow-archer](https://github.com/MrBisonte/crow-archer).

**Open the site: https://mrbisonte.github.io/flightdeck/**

[![The word flightdeck in pixel letters, with an archer and three crows](web/public/preview.png)](https://mrbisonte.github.io/flightdeck/)

```
   JSONL  -->  Parquet  -->  typed model  -->  curated views  -->  PostgreSQL
   raw log     partitioned   under a         analytics           and exporters
                             contract
```

| Word | Meaning here |
|---|---|
| Record | One line that the game sends, about one a second |
| Recording | The records of one page load of the game |
| Run | One play, from the start to its end. One recording can hold several |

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

Those two counts come from the committed fixtures.

## Three rules this repository follows

| Rule | Result |
|---|---|
| **Drop nothing** | A bad record moves to `quarantine` with a reason. The counts reconcile |
| **Build from local files** | `./demo.sh build` uses no network. The exporter prints its payloads and exits |
| **Claim only what runs** | Snowflake stays a documented path. The pipeline needs no external service |

## The site

| Page | Answers |
|---|---|
| [Home](https://mrbisonte.github.io/flightdeck/) | What is this, and what did it catch? |
| [Play](https://mrbisonte.github.io/flightdeck/play/) | What happened in the runs, the fights and on the maps? |
| [Trust](https://mrbisonte.github.io/flightdeck/trust/) | Which records did it refuse, and what do the clocks and silences say? |
| [Tuning](https://mrbisonte.github.io/flightdeck/tuning/) | How does each game version play? |
| [Explore](https://mrbisonte.github.io/flightdeck/explore/) | What does your own SQL say? It runs in the browser, with no server |

Every number is the result of a query, and the page shows that query. The build
writes plain HTML, so a page is complete with JavaScript off.

A player who adds `?rec=1` to the address of the game sees a notice and a code, and
makes a recording: [Record a run](https://github.com/MrBisonte/crow-archer#record-a-run).
The daily copy, at 05:00 UTC, brings new recordings into a public store and rebuilds the
site. [docs/recordings.md](docs/recordings.md) says what the store keeps, and how to
delete a recording with its code.

## Quickstart

| Tool | Version |
|---|---|
| `duckdb` on PATH | 2.0.1, the version that CI and `requirements.txt` pin |
| Python | 3.11 or newer |
| A bash shell | any |

```bash
git clone https://github.com/MrBisonte/flightdeck && cd flightdeck
pip install -r requirements.txt
./demo.sh build
```

That builds the warehouse from the committed fixtures, in a few seconds.

| Command | Does |
|---|---|
| `./demo.sh build` | The five steps that write the warehouse: `raw`, `typed`, `curated`, `gold`, `publish` |
| `./demo.sh check` | The checks and the tests, in some minutes. Run it after `build` |
| `./demo.sh load` | Loads PostgreSQL in Docker. Without Docker, it loads a local file |
| `./demo.sh export` | Prints the payloads of the exporters |
| `./demo.sh` | All of them |

Each of the five steps also runs alone, for example `./demo.sh curated`.

To build with the public recordings too, copy the store first. This needs the
[`gh` command](https://cli.github.com) and its login:

```bash
python scripts/recordings.py pull warehouse/store && ./demo.sh build
```

To see the site on your computer, build first. The site needs Node 22.23.4 or newer.
[web/README.md](web/README.md) says how a page is built, and which rules a test enforces.

```bash
cd web && npm ci && npm run dev
```

## The fixtures

The four log files in `fixtures/raw/` hold 1546 records of real play, from 17
recordings. Two files contain alarms and an uncaught error. The other two contain
none. One of those two came from the published game and not from a dev server, so the
data has two origins to compare. The public recordings are not in this repository's
files, and their totals change daily. The site shows them.

## What it answers

| View | Question |
|---|---|
| `clock_skew` | Does the page clock agree with the server clock? |
| `gap_explained` | When did the page stop? Why? |
| `quarantine` | Which records failed the contract, and why? |
| `loss_accounting` | How much telemetry did the system lose? |
| `kill_reconciliation` | Does the HUD counter agree with the crow kills in the event ring? |
| `fact_run` | What happened in one run? One recording can hold several |
| `run_replay` | What happened in one run, on one time axis? |
| `build_hero_balance` | How strong is each character in each game version? |

<details>
<summary>The other views</summary>

| View | Question |
|---|---|
| `session_summary` | What happened in each recording? How did it end? |
| `incident_timeline` | How long after a crash did the watchdog notice? |
| `frame_time_by_span` | What is p50 and p95 per frame section? |
| `dimension_coverage` | Which documented values did nobody play? |
| `unknown_values` | Which values did the game send that the contract does not know? |
| `sessions` | Which address of the game did each recording come from? |
| `character_usage` | Which characters do players pick, and how many kills do they get? |
| `reference_history` | What did the playbook say about this character, boss or map before, and when did it change? |
| `reference_governance` | How much of the reference data is under version control, per dimension? |
| `run_pulse` | What did a run look like, second by second? |
| `run_scorecard` | Who scored most, and how fast? |
| `run_kill_events` | When did each kill land, to the millisecond? |
| `kill_bursts` | How many kills landed in one hit? |
| `kill_streaks` | How many kills chained inside a second? |
| `run_funnel` | How far did each run get? |
| `character_combat` | How does each character fight? |
| `home_facts` | What does the whole warehouse hold, in one row? |
| `refused_by_reason` | How many records did each contract rule refuse? |
| `fact_stage` | What happened on each map of a run, and how did the player leave it? |
| `stage_progress` | How many runs reached each map, and how did they end there? |
| `hero_actions` | Which weapons and abilities did each character use, and which does the log not show? |
| `kill_group_summary` | How many kills came in bursts and streaks, per character? |
| `kill_group_sizes` | How big were the bursts and the streaks? |
| `build_summary` | What did each game version do: play, deaths, bosses, errors, alarms? |
| `build_incidents` | Which errors and alarms did each game version have? |

</details>

## Layout

| Path | Content |
|---|---|
| `contracts/flight_log.yml` | The data contract: enums, caps, required fields |
| `contracts/game_schema.json` | The names that the game can send, copied from the game |
| `contracts/wire_schema.jsonl` | One full record of each kind. A test checks that the raw layer names every field in it |
| `fixtures/raw/` | Four log files of real play, sanitized |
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

## Read more

| Document | Says |
|---|---|
| [Architecture](docs/architecture.md) | The full picture, end to end |
| [Defect log](docs/defect-log.md) | What broke on the way there |
| [ADR 0001](docs/adr/0001-query-the-warehouse-in-the-browser.md) | Why the reader's SQL runs in the browser |
| [ADR 0002](docs/adr/0002-version-the-reference-dimensions.md) | Why two dimensions keep their history and the others do not |
| [ADR 0003](docs/adr/0003-declare-valid-time-in-the-reference-files.md) | Where the dates in that history come from |
| [ADR 0004](docs/adr/0004-join-run-states-as-of.md) | Why run states keep a history too |
| [ADR 0005](docs/adr/0005-build-the-site-with-astro.md) | Why the build writes the numbers, and Astro replaced Observable Framework |

## License

[MIT](LICENSE)
