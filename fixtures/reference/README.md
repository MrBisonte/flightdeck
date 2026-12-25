# Reference dimensions

This directory holds the second source in the pipeline.

Telemetry says which values **occurred**. It cannot say which values are
**possible**. Five of these tables carry the documented domain. The sixth,
`origins.csv`, carries the places the game runs.

```
   telemetry     "the player chose archer"      what happened
        +
   reference     "5 characters exist"           what could happen
        =
   coverage      "4 of 5 played, sapper never"  what nobody tested
```

## Source

The members of five tables come from the lists in
[`contracts/game_schema.json`](../../contracts/game_schema.json). crow-archer
generates that file from its own source. Each table adds a description.

| Table | Rows | List in `game_schema.json` |
|---|---|---|
| `app_states.csv` | 15 | `state` |
| `modes.csv` | 3 | `mode` |
| `characters.csv` | 5 | `char` |
| `boss_kinds.csv` | 5 | `boss` |
| `maps.csv` | 5 | `map` |

## Versions and dates

`app_states.csv`, `characters.csv`, `boss_kinds.csv` and `maps.csv` hold one row
per version, and each row declares when it was valid.

| Column | Meaning |
|---|---|
| `valid_from` | UTC commit date of the first crow-archer `master` commit whose `src/` contains the key as a quoted literal |
| `valid_to` | Empty while the version is in force |

To change a description, give the current row a `valid_to` and add a row that
starts at the same instant. To withdraw a member, give its row a `valid_to` and
add nothing. Never edit a description in place or delete a row: the file is
the history, and every build rebuilds the dimension from it.

To reproduce a date, run this in a crow-archer clone:

```bash
git log origin/master --reverse -G"[\"'\`]sapper[\"'\`]" --format=%cI -- src | head -1
```

## `origins.csv`, the sixth table

This one has a different source. The playbook documents the wire format, and
the wire format carries no origin. It carries `href`, so
[`pipeline/10_typed.sql`](../../pipeline/10_typed.sql) parses the origin out of
that and joins it here.

| Column | Meaning |
|---|---|
| `origin` | Scheme, host and port, with no path and no trailing slash |
| `kind` | `local`, `private` or `public`. The class a masked origin keeps |
| `may_publish` | Whether `warehouse/curated` may carry the origin itself |
| `note` | Which deployment this row describes |

Two consumers read the file and neither keeps its own copy.

| Consumer | Rule |
|---|---|
| [`scripts/sanitize_flightlog.py`](../../scripts/sanitize_flightlog.py), live capture | `href` keeps a listed origin. Every other string keeps only an origin whose `may_publish` is true, because free text has no column the publish step could withhold |
| [`pipeline/25_publish.sql`](../../pipeline/25_publish.sql) | Withholds `sessions.origin` at the boundary of the public site unless `may_publish` is true |

The `.invalid` row is the mask. RFC 2606 reserves that suffix, so a mask can
never name a real host. One mask and not one per class: a class for an unlisted
origin could only be a guess at its host name. Listing the mask keeps one rule
for the gate and one join for the pipeline, rather than a special case in each.

The list works one way. The sanitizer masks any origin no row names, and passes
none of them through. A missing row costs a masked value. A missing rule costs
a disclosure, and DEF-13 in [`docs/defect-log.md`](../../docs/defect-log.md)
shows what that disclosure looked like.

## Why the join matters

The join does two jobs.

1. **It conforms the dimensions.** A run state becomes a typed key. It stops
   being a loose string.
2. **It exposes coverage gaps.** A documented value that never appears is a gap
   in the recorded sessions. Telemetry alone hides that gap.

## The result on the committed fixtures

| Dimension | Played | Documented | Coverage | Never played |
|---|---|---|---|---|
| `state` | 11 | 15 | 73% | controls, mapselect, multiplayer, win |
| `mode` | 1 | 3 | 33% | siege, waves |
| `map` | 3 | 5 | 60% | bastion, cavern |
| `char` | 4 | 5 | 80% | sapper |
| `boss` | 4 | 5 | 80% | commander |

Use the `dimension_coverage` view to reproduce this table.

## Drift protection

The contract in `contracts/flight_log.yml` and the five tables repeat the lists
in `contracts/game_schema.json`. `tests/test_contract.py` compares them. The test
fails when they differ, and the message names the missing value. It pins the `kind` column of `origins.csv` against the same contract,
even though that table describes a deployment rather than the game.

```
   game_schema.json  -->  contracts/flight_log.yml  --+
                                                      +--> test_contract.py compares
   game_schema.json  -->  fixtures/reference/*.csv  --+
```
