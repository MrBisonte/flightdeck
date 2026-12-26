# Recordings from the game server

A player who opens the game with `?rec=1` sees a notice and records a run. A daily
job copies that recording into a public store. The pipeline reads the store beside
the fixtures.

```
  GAME SERVER                      DAILY JOB, 05:00 UTC                  THIS REPOSITORY, RELEASES
  -----------                      --------------------                  -------------------------
  session-<ISO>_<cid>.jsonl

  GET  list             ------->   closed, and not copied?
  GET  file             ------->   build each record again
                                   replace the rows of that page load -> data-2026-12
                                                                           recordings-2026-12.parquet
  POST copied, sha256   <-------   confirm the bytes that arrived
  deletes a copied file                                               -> data-index
  after 30 days                                                            deleted.parquet
                                                                           last_fetch.parquet
```

The confirmation comes last. A job that stops at any step leaves the recording
unconfirmed, so the next job copies it again and replaces its rows.

## Commands

| Command | Result |
|---|---|
| `python scripts/recordings.py fetch` | Copies each closed recording that has no copy |
| `python scripts/recordings.py delete CODE` | Removes the recording with this code from the store, and blocks the code |
| `python scripts/recordings.py pull warehouse/store` | Copies the public store to this computer. `./demo.sh build` then reads it |
| `python scripts/recordings.py import DIR --ids FILE` | Adds the page loads that FILE names from the local logs in DIR, by the same rules as `fetch`. It refuses one that `fixtures/raw` holds |

`--store DIR`, before the command, uses a local folder in place of the Releases.
Without it, the commands need `gh` and its login.

| Setting | Used by | Value |
|---|---|---|
| `FLIGHT_READ_KEY` | `fetch` | The key that the game server has under the same name |
| `RECORDING_CODE_KEY` | `fetch`, `delete`, `import` | 32 characters or more, from `openssl rand -hex 32` |
| `FLIGHT_SERVER_URL` | `fetch` | Optional. Another game server, over https |

> **Warning.** Keep a copy of `RECORDING_CODE_KEY`. GitHub does not show a secret
> again, and `delete` runs on your computer. A new key does not find old recordings.

## Delete a recording

The player gives the code from the notice, which is 8 characters.

| The store has | Result | Exit code |
|---|---|---|
| One recording with the code | Its rows go. The code is blocked | 0 |
| More than one | All of them go. The player asked for the code, and a random code does not repeat by chance | 0 |
| None | The code is blocked, so a recording that still waits on the server is never stored | 3 |

Nobody sends a code for a recording that is harmful. For that one, give `delete` its
`page_load`, the 32 hex digits in the store. It then blocks the code of that recording.

A blocked code is one row in `deleted.parquet`. It holds the tag of the code, which
nobody can turn back into the code without the key. The fetch does not store a
recording with a blocked code. It does confirm it, so the server deletes the file
after 30 days. Each fetch also removes any row with a blocked code, which finishes a
delete that stopped half way.

A delete can run while a fetch runs. The fetch reads `deleted.parquet` again before
each write to the store and before it confirms, so the delete wins.

The site shows a deleted recording until its next build. Run
`gh workflow run ci.yml` to build it now.

## The store

One Parquet file holds one month, by the time in the recording's file name. One row
is one record.

| Column | Type | Content |
|---|---|---|
| `session_id` | VARCHAR | The time in the file name, UTC |
| `page_load` | VARCHAR | The first 32 hex digits of the sha256 of the page load id |
| `code_tag` | VARCHAR | The first 32 hex digits of an HMAC-SHA256 of the code, under `RECORDING_CODE_KEY` |
| `line_no` | INTEGER | The order of the record in its file |
| `wire` | VARCHAR | The record, built again as JSON |

`last_fetch.parquet` has one row: `last_success_at`, `recordings_copied`,
`recordings_refused` and `running_since`. A run writes it only when every recording got
an answer. The raw layer reads the first three as the relation `fetch_status`. They are
NULL in a build without a store. `running_since` starts again after three days without
a run that succeeded.

### What a record keeps

Anybody can post to the game server. So the job copies no free text. It reads each
record under the schema in `pipeline/00_raw.sql` and builds a new one, by type.

| In the recording | In the store |
|---|---|
| A name of the game: a state, a mode, a map, a hero, a boss, an alarm class, a game event | The name, when a list has it. If not, `withheld` |
| A tag of the debug data: a record kind, a tab state, a trace level, the level, source and code of a log line, a key | The same rule |
| A number | The same value inside the range of its field. Outside it, null. Infinity and NaN are in no range |
| True or false | The same value |
| `cid` | The same hash as `page_load` |
| `build` | The build id, by the `build_name` rule |
| `ua` | The browser family |
| `href` | The origin and `/`, when [origins.csv](../fixtures/reference/origins.csv) lets it publish. A withheld local origin becomes `http://localhost/`, and one that no row names becomes `http://masked.invalid/` |
| `msg`, `stack`, and any text field with no rule | `withheld` |
| The message of a trace | `120 frames`, built again from its number |
| A log message of any other source but the game's event bus | `withheld` |
| `events` | The first 401 entries, one more than the largest cap of the contract. So the pipeline still quarantines a record over the cap |
| `events.data.kind` of a game event | A name, by the rule for a name |
| `events.data.rows` of a trace | One row for each span at most, built again from its span and its numbers. A row that does not parse, or that has a number outside its range, is dropped |
| `blockers.heldKeys` | Each key once, in the order of the alphabet, 16 at most. A key that no list has is `withheld`, and it still counts |
| `trace.spans` | The entries whose key is a span of the contract |
| Any other key of `events.data`, and a field the raw layer does not name | Dropped. The job prints how many there are in each object, never a name or a value |

A name comes from one of three lists.

| List | Holds |
|---|---|
| `contracts/game_schema.json` and `contracts/flight_log.yml` | What the pipeline knows |
| The game's own `schema/flight-log.json`, read at the start of each run | What the game has today. So a hero that the game added is kept, and the pipeline flags it as an unknown value until the contract has it |
| `GAME_SOURCE` in [recording_rules.py](../scripts/recording_rules.py) | The names with no list in the game's schema: the tags of a log line, the kinds of an event, the keys |

The pipeline flags `withheld` as an unknown value, so a record with a word of a
stranger stays, and the contract counts it.

`LIMITS` in the same file has the range of each number. A range is wider than any real
run. A false number inside its range is still stored: the job cannot tell a believable
false score from a real one.

`tests/test_store_equals_raw.py` builds the warehouse from the same recordings twice,
once from the raw files and once from the store. Every published relation is equal,
except `client_id` and the columns that hold an error message or a stack.

## A recording the job does not store

The job goes on with the others, prints the reason, and shows a warning on the run.

```
  first refusal         day 25                       then
  |---------------------|----------------------------|
  refused on each run   confirmed, not stored        the server deletes it, 30 days
                                                     after its last write
```

You have 25 days to correct a wrong refusal. They count from the last write or from
`running_since`, whichever is later. So the first run lets nothing go, and neither does
the first run after an outage. From day 25 on, the job confirms the file
without a copy and says how many it let go. Without this, refused files would fill
the server, which holds 2000 page load files at most.

| Reason | Cause |
|---|---|
| `NO_NOTICE` | No `hello` record says that the player saw the notice. A recording from before the notice is one |
| `NO_PAGE_LOAD` | The file name has no page load id, so no code could delete the recording later |
| `NO_RECORDS` | No line is a record of this page load |
| `TOO_LARGE` | The file is over 200 MB |
| `UNREADABLE` | DuckDB cannot read the file |
| `NOT_SENT` | The server answered with an error, or sent fewer bytes than it announced. The job never lets this one go, because it says nothing about the recording |

A line that is no JSON, or that belongs to another page load, is left out and
counted. A record of the right page load with a wrong value stays, and the contract
quarantines it.

## The daily run

| Situation | The run | The site |
|---|---|---|
| New recordings | Green | Shows them |
| A secret is missing, or the server does not answer | Red, with the cause on its page | Builds from the stored recordings |
| The game's schema cannot be read | Red. The job copies and confirms nothing, and the next run tries again | Builds from the stored recordings |
| The Releases cannot be read | Red | Stays as it was |
| The game names a value the contract does not have | Red, with each value | Builds. The pipeline flags the value |
| Pull request or push | Reads the public store. Has no secret and copies nothing | A push to `main` deploys |

`scripts/check_game_schema.py` does the comparison with the game. Until the game
publishes `schema/flight-log.json`, it says so and passes.

## Setup, once

1. Make a read key. Give the same value to the game server and to this repository.
   Each `gh` command asks for the value and does not show it.

   ```bash
   gh secret set FLIGHT_READ_KEY --repo MrBisonte/flightdeck
   ```

2. Make a second key with `openssl rand -hex 32`, and save it in a password manager.

   ```bash
   gh secret set RECORDING_CODE_KEY --repo MrBisonte/flightdeck
   ```

3. Start the first run and look at its page.

   ```bash
   gh workflow run ci.yml --repo MrBisonte/flightdeck
   ```
