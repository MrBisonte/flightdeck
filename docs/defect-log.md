# Defect log

Every defect found while building this repository: what broke, why, and what
fixed it.

The log exists because a pipeline that finds problems in
data has to account for the problems in its own build. This log lists thirty-eight
defects. All of them are closed.

## Summary

| Severity | Count | Meaning |
|---|---|---|
| High | 28 | Would reach a user, break a run, or disclose information |
| Medium | 10 | Caught inside the build, or degrades quality without breaking it |

| Category | Count |
|---|---|
| Data contract and schema | 25 |
| Tooling and gates | 8 |
| Build and packaging | 3 |
| Process | 2 |

## Which control caught what

The table shows which control earned its place.

| Found by | Count | Defects |
|---|---|---|
| Running a gate | 3 | DEF-01, DEF-03, DEF-15 |
| Unit or integration test | 3 | DEF-02, DEF-04, DEF-11 |
| Live run | 7 | DEF-08, DEF-09, DEF-13, DEF-14, DEF-16, DEF-20, DEF-27 |
| CI | 2 | DEF-05, DEF-06 |
| Manual check | 5 | DEF-07, DEF-12, DEF-30, DEF-33, DEF-34 |
| Peer or code review | 14 | DEF-10, DEF-22, DEF-23, DEF-24, DEF-25, DEF-26, DEF-28, DEF-29, DEF-31, DEF-32, DEF-35, DEF-36, DEF-37, DEF-38 |
| Audit against the game source | 4 | DEF-17, DEF-18, DEF-19, DEF-21 |

```
   tests + gates   ->  6 defects   found before anything ran end to end
   CI              ->  2 defects   found on a clean machine, not this one
   live run        ->  7 defects   found only by running the real path
   review          -> 14 defects   found only by a second reader
   source audit    ->  4 defects   found only by reading the game's own code
```

Only a live capture reached DEF-08, DEF-09, DEF-13, DEF-14, DEF-16, DEF-20 and DEF-27,
and no test found them. That is the argument for running the real path rather than assuming.

## The register

### DEF-01. The scan matched its own pattern file

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Tooling and gates |
| **Symptom** | The scan reported its own pattern file as a hit |
| **Root cause** | The scan kept its patterns in a tracked file, so the file matched itself |
| **Resolution** | The published scan checks credential shapes only |
| **Found by** | Running the gate |
| **Fixed in** | `899d499` |

### DEF-02. The sanitizer was not idempotent

| Field | Detail |
|---|---|
| **Severity** | Medium |
| **Category** | Tooling and gates |
| **Symptom** | A second sanitizer run changed `Chrome` to `Other` |
| **Root cause** | The browser family lookup matched on a version token such as `Chrome/`. An already trimmed value carries no token, so it fell through to the default |
| **Resolution** | The lookup returns an already trimmed value unchanged. A byte comparison on the committed fixtures proves the second run changes nothing |
| **Found by** | Unit test |
| **Fixed in** | `7665e1c` |

### DEF-03. Every contract cap check passed without testing anything

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | The curated layer reported the event cap as `NULL` |
| **Root cause** | The caps were session variables. A session variable does not survive a new connection, so a later layer read `NULL`. Every comparison against `NULL` passed silently |
| **Resolution** | The caps are a table in the warehouse. A test forbids the session variable form returning |
| **Found by** | Running the layer and reading the output |
| **Fixed in** | `c467220` |

**Note.** This defect is the reason the log is worth keeping. A control that
always passes looks identical to a control that works.

### DEF-04. A session with no alarm and no error crashed the typed layer

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | The typed layer failed to bind against a clean session |
| **Root cause** | A log with no alarm and no error contains no `class`, `blockers`, `trace`, `msg` or `stack` column at all. The typed layer referenced columns that the source never created |
| **Resolution** | `contracts/wire_schema.jsonl` holds one populated record of each kind. The raw layer reads zero rows from it and unions by name, so every documented column exists whatever the source contained |
| **Found by** | Integration test |
| **Fixed in** | `77370de` |

**Note.** A clean session is the most likely result of a live capture. This
defect would have stopped a live run.

### DEF-05. The demo script was not executable

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Build and packaging |
| **Symptom** | CI stopped with exit code 126 |
| **Root cause** | Windows does not track the execute bit. Every file with a shebang entered the repository as mode 644 |
| **Resolution** | The execute bit is set in the index for the six affected files |
| **Found by** | CI |
| **Fixed in** | `e1a0638` |

**Note.** The CI failure was the smaller problem. The quickstart in the README
starts with `./demo.sh`, so it would have failed for every reader on Linux or
macOS.

### DEF-06. The CI install step could not fetch the query engine

| Field | Detail |
|---|---|
| **Severity** | Medium |
| **Category** | Build and packaging |
| **Symptom** | The install step returned HTTP 404 and the build stopped |
| **Root cause** | The step piped an install script into `sh`. The script requires `bash`, and it resolved a 404 for the latest release tag |
| **Resolution** | CI downloads a pinned release asset. The engine version is now explicit in the workflow |
| **Found by** | CI |
| **Fixed in** | `9662508` |

### DEF-07. The documentation checker missed long sentences

| Field | Detail |
|---|---|
| **Severity** | Medium |
| **Category** | Tooling and gates |
| **Symptom** | Documents passed the checker while breaking its rules |
| **Root cause** | The checker read one line at a time. Markdown wraps a sentence over several lines, so one long sentence counted as two short ones |
| **Resolution** | The checker joins a paragraph before it measures anything. The corrected version found two real violations on its first run |
| **Found by** | Manual check of a passing result |
| **Fixed in** | `1fb601f` |

### DEF-08. The live capture path was unreadable by the query engine

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Tooling and gates |
| **Symptom** | A live run failed at the first step with a file not found error |
| **Root cause** | The runner passed a shell style path. The query engine is a native Windows binary and cannot resolve it |
| **Resolution** | The runner converts the path where a converter exists, and passes it through unchanged elsewhere |
| **Found by** | Live run |
| **Fixed in** | `78b5e26` |

### DEF-09. The page load id landed as a UUID column, not a text column

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | The typed layer could not combine the recorded id with a derived one |
| **Root cause** | The recorder mints the id with a UUID generator where the browser context allows it. The JSON reader infers UUID for such a value. The recorder falls back to a plain string elsewhere, so the same column could arrive with two different types |
| **Resolution** | The raw layer casts the id to text. Two tests cover it: one with a real UUID, one mixing both id shapes in a single load |
| **Found by** | Live run |
| **Fixed in** | `78b5e26` |

**Note.** The failure was visible. The damage was not. Two captures taken in
different browser contexts write two different types for one column. A read
across those partitions then fails later, far from the cause.

### DEF-10. A four line problem was fixed by deleting a hundred and thirty eight lines

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Process |
| **Symptom** | A coordination file was removed from version control to remove four lines of local paths |
| **Root cause** | The fix addressed the file rather than the four lines. Version control was that file's distribution mechanism, so removing it also stopped it reaching a second clone and any new working copy |
| **Resolution** | The removal is reverted. The four lines are generic, and the file stays in the tree. Every operational note it carries is unchanged |
| **Found by** | Peer review |
| **Fixed in** | `02547c0`, in the game repository |

**Note.** No test could have caught this. The change was valid, passed every
gate, and would have deleted a working file from another copy of the repository
on merge. A second reader caught it.

### DEF-11. Test data was unrealistic, so a defect passed through

| Field | Detail |
|---|---|
| **Severity** | Medium |
| **Category** | Process |
| **Symptom** | The schema tests passed while DEF-09 was present |
| **Root cause** | The tests used a short placeholder id. A placeholder does not look like a UUID, so the reader inferred text and the tests never exercised the real type |
| **Resolution** | The tests now use a real UUID, and a second test mixes both id shapes |
| **Found by** | The live run that found DEF-09 |
| **Fixed in** | `78b5e26` |

**Note.** The test suite was green and wrong. Sample data that does not resemble
production data tests the harness, not the system.

### DEF-12. A live capture reached the output unsanitized

| Field | Detail |
|---|---|
| **Severity** | Medium |
| **Category** | Tooling and gates |
| **Symptom** | The exporter payload carried a full user agent string, including the browser build |
| **Root cause** | The sanitizer ran only when preparing fixtures. The live capture path read the log directly, so a live run bypassed it |
| **Resolution** | The live path sanitizes into a working directory first. Live and fixture inputs now take the same route |
| **Found by** | Manual check of a live run |
| **Fixed in** | this commit |

**Note.** The fixture path was clean and stayed clean, which is why no test
caught this. The defect lived only on the path that skipped the step.

### DEF-13. The scrub named its fields, so it missed the rest

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Tooling and gates |
| **Symptom** | A dev server origin reached `error_report`, `incident_timeline` and `session_context`, all three published |
| **Root cause** | `sanitize_record` scrubbed origins from `ua`, `href` and `stack` by name. `err.msg` and every nested event body were on no list. The gate checked for filesystem paths and never for an origin, so it reported clean |
| **Resolution** | The scrub walks every string in the record at any depth, and the gate rejects any origin whose host is not `localhost` |
| **Found by** | Live run, on a capture built to look like a real one |
| **Fixed in** | this commit |

**Note.** DEF-12 moved the live path through the sanitizer. This defect was
inside the sanitizer, so that fix could not reach it. A list of field names is
only correct until someone adds a field.

### DEF-14. The load step hid why Docker refused

| Field | Detail |
|---|---|
| **Severity** | Medium |
| **Category** | Tooling and gates |
| **Symptom** | `./demo.sh load` from a second checkout printed a `CalledProcessError` traceback and no cause |
| **Root cause** | `start_postgres` ran `docker compose up` with `check=True` and `capture_output=True`, so the compose output went into an exception nobody read. The real message said the container name was already in use. `container_name` and the port are both pinned, so a second checkout cannot start its own PostgreSQL, and compose fails rather than reusing the running one |
| **Resolution** | The step adopts a container that already reports healthy. A compose failure now raises `LoadError` carrying the last three lines of the compose output and a hint that names a command which exists |
| **Found by** | Live run of the pipeline from a second copy of the tree |
| **Fixed in** | this commit |

**Note.** The traceback proved a failure and explained nothing, which is the
same shape as DEF-03 and DEF-11. A control that reports without a reason costs
more than it saves.

### DEF-15. A committed fixture kept a dev server port

| Field | Detail |
|---|---|
| **Severity** | Medium |
| **Category** | Tooling and gates |
| **Symptom** | One fixture carried `http://localhost:8090/src/sim/pathfinding.ts` inside a nested event body. `fixtures/SANITIZATION.md` says the scrub removes that port |
| **Root cause** | The gate allowed any host reading `localhost`, port and all. The scrub that walks the whole record arrived with DEF-13, and nobody ran it again over the already committed files. The gate could not tell a stale fixture from a fresh one, so it reported clean |
| **Resolution** | The gate names the origins a file may carry instead of matching a host shape. A fixture may carry only the scrub output, `http://localhost`. A file the current scrub did not write now fails. The one stale file went through the scrub again, which moved one line and no record count |
| **Found by** | Running a gate, after tightening it to an allowlist |
| **Fixed in** | this commit |

**Note.** The pattern is DEF-03 and DEF-11 again. The check ran, it passed, and
it tested less than its documentation claimed. Replacing a shape match with a
list of known values is what made the difference.

### DEF-16. Two page loads at once counted as one

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | A capture holding one real run reported 333 runs, one character, and 211 boss encounters with no outcome |
| **Root cause** | `page_load_seq` counted `hello` records by arrival within a file. The counter moves on `hello` and on nothing else, so once a second browser said hello every record from both carried the same number. Every window in the warehouse partitions on `(session_id, page_load_seq)`, so two players' pulses interleaved by arrival read as one page load changing state once a second, and every `in_run` pulse looked preceded by a not-`in_run` one |
| **Resolution** | `client_id` decides the number. Each client is ranked by when it first arrived, so the column means what its name says. The orphan quarantine rule and the `clean` filter both named `page_load_seq = 0` and now name the condition itself, `precedes_first_hello` |
| **Found by** | Live run, with a second browser left recording during the session |
| **Fixed in** | this commit |

**Note.** The wire format has carried `cid` since round 6, and `client_id`
already used it. Only the sequence was still counting arrivals. The defect
could not appear on the committed fixtures, because one person on one machine
never has two page loads open at once. A deployment is the case where that
stops being true.

### DEF-17. The site called a correct kill counter broken

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | The Players page reported a defect in the game: a kill counter that stops after the first stage |
| **Root cause** | The counter on the game screen counts crows. The pipeline compared it with crow and skeleton kills together. Skeletons appear from the second stage, so the two numbers part there. The differences of 36 and 7 are the skeleton kills of those two runs |
| **Resolution** | `run_kill_events` names the victim of each kill. `fact_run` publishes crow, skeleton and soldier kills apart. `kill_reconciliation` compares the counter with crow kills, and all eight runs agree |
| **Found by** | Audit against the game source |
| **Fixed in** | `47781d0` |

### DEF-18. Enemy bolts counted as the wizard's shots

| Field | Detail |
|---|---|
| **Severity** | Medium |
| **Category** | Data contract and schema |
| **Symptom** | `character_combat` reported 200 wizard shots. The wizard fired 138 |
| **Root cause** | The view counted `ICE_BOLT_FIRED` as a player weapon. Ice skeletons emit that event |
| **Resolution** | `shots` counts `WEAPON_FIRED` only |
| **Found by** | Audit against the game source |
| **Fixed in** | `47781d0` |

### DEF-19. The site said the game records no boss defeat

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | Four defeated bosses appeared as `progressed`, with a note that no defeat event exists |
| **Root cause** | The game emits `BOSS_DEATH_START`. No query read it |
| **Resolution** | `fact_boss_encounter` places the event inside the fight and reports `defeated`. Four of the nine fights carry it, and the other five do not |
| **Found by** | Audit against the game source |
| **Fixed in** | `85987ca` |

### DEF-20. A key held during an alarm stopped the load

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | The raw step failed with a malformed JSON error on a real recording |
| **Root cause** | `contracts/wire_schema.jsonl` declares `heldKeys` with an empty list, so DuckDB typed it as a list of JSON. A key name such as `d` is not JSON |
| **Resolution** | The template holds one key name, so the column is a list of text |
| **Found by** | Running the pipeline on local recordings |
| **Fixed in** | `8bbaad7` |

### DEF-21. Play newer than the contract disappeared

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | On a recording made for the test, a fight against the `commander` was missing from the boss table. Twenty soldier kills counted as zero. Twenty records were in quarantine and in the clean count at the same time |
| **Root cause** | The boss list was a hand copy from before the game added `commander`. The boss table started from that list, so an unknown boss had no row. No query read `SOLDIER_KILLED`. An unknown value created a quarantine row, but the record stayed clean |
| **Resolution** | `contracts/game_schema.json` carries the lists of the game, and a test compares them with the reference files. An unknown value stays in every number and appears in `unknown_values`. Quarantine holds broken records only |
| **Found by** | Audit against the game source |
| **Fixed in** | `81ad9ae` |

### DEF-22. A wrong page clock removed every kill

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | A run on a page clock 5 s slow kept a counter of 7 and showed 0 kill events. Its boss defeat read as `unresolved` |
| **Root cause** | An event carries the page clock. The join to a run compared it with `srv` and allowed 1.5 s |
| **Resolution** | `events.arrived_ts` moves each event to the server clock, by `srv - wall` of the record that carried it |
| **Found by** | Code review |
| **Fixed in** | `6f829da` |

### DEF-23. A retry of the crow king read as a broken counter

| Field | Detail |
|---|---|
| **Severity** | Medium |
| **Category** | Data contract and schema |
| **Symptom** | The counter said 12 and the log held 2 crows |
| **Root cause** | A retry puts the counter back to the 10 kills that called the boss. They belong to the run before |
| **Resolution** | A run that opens on the boss entrance counts from its own first value |
| **Found by** | Code review |
| **Fixed in** | `6b5902f` |

### DEF-24. The published page load id was the code that deletes a recording

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | `sessions`, `fact_run` and four more files carried the whole `cid` |
| **Root cause** | The first 8 characters of the `cid` are the code a player quotes to have a recording deleted. `client_id` was the `cid` |
| **Resolution** | `client_id` is a hash of the `cid`. The `cid` stays in the raw layer, which nobody publishes |
| **Found by** | Code review |
| **Fixed in** | `964db8c` |

### DEF-25. One malformed record stopped the whole build

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | One event with text in its `id` ended the build |
| **Root cause** | The game server takes a record from anyone. The reader inferred each type from the data, and later steps cast without a fallback |
| **Resolution** | The raw layer reads each line under one fixed schema. A value of the wrong type reads as NULL in that record only. `tests/test_hostile_records.py` puts eleven bad values in every place of every record kind |
| **Found by** | Code review |
| **Fixed in** | `3e157e0` |

### DEF-26. A name field published any text

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | A state or a build could hold a sentence, and the site showed it |
| **Root cause** | The published files copied each name as sent |
| **Resolution** | A name with a space, a slash or another such character becomes `withheld`. `unknown_values` still counts it. An error message is free text, and it still publishes |
| **Found by** | Code review |
| **Fixed in** | `964db8c` |

### DEF-27. A run lost the kills of its last second

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | One of 39 runs held 77 kills by the counter and 80 by the events |
| **Root cause** | Three crows died in the second in which the player died. The counter that holds them arrives on the `gameover` pulse, and that pulse is not part of the run |
| **Resolution** | `fact_run.kills` adds what the counter gained on the first pulse after the run. A counter that went down adds nothing |
| **Found by** | Live run |
| **Fixed in** | `b0c7f7d` |

### DEF-28. The pause after a page that ended read as a silent page

| Field | Detail |
|---|---|
| **Severity** | Medium |
| **Category** | Data contract and schema |
| **Symptom** | The site said that a tab was visible all through a stall of 472 seconds. The page had stopped, and another one opened |
| **Root cause** | One log file can hold several page loads. The gap ended with the hello of the next one, and a hello has no tab state, so the rule read it as a visible tab |
| **Resolution** | `gap_causes` looks at both ends of the gap. From a goodbye to a hello is `between two page loads`. Without the goodbye it is `page stopped without a goodbye`, which stays unexplained, because a page that hangs sends none |
| **Found by** | Code review |
| **Fixed in** | `f8f4da7` |

### DEF-29. Time in a background tab counted as play

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | The site reported 18.0 minutes of play in the fixtures, and the clock of the game says 10.5. The kill rate of the ranger read 20.3 a minute and is 63.3 |
| **Root cause** | The pipeline added up the server time between beats with the state `playing`. In a background tab the game stops its clock and keeps that state |
| **Resolution** | `run_pulse.played_s` holds what the clock of the game gained, and every play time sums it. A beat without a clock falls back to its state |
| **Found by** | Code review |
| **Fixed in** | `5d829a0` |

### DEF-30. Runs of different recordings shared one bar

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | The chart of run lengths on the Game page drew 11 bars for 40 runs, and 7 bars for the 8 runs of the fixtures |
| **Root cause** | The chart named a run by its page load and run number. Each recording starts both from 1, so runs of two recordings had one name, and the chart added their times |
| **Resolution** | The name of a run carries the day and time of its recording. The page and its test left with the old site |
| **Found by** | Manual check of the live site, after 31 more runs were published |
| **Fixed in** | `22070c8` |

### DEF-31. The usual clock difference read 35 ms

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | Trust said that the clocks of the public game usually differ by 35 ms. The two page loads differed by 523 and 593 ms |
| **Root cause** | The query took the median first and the distance from zero after. One clock was ahead and one was behind, so they cancelled |
| **Resolution** | The query takes the distance first. A test has one clock ahead and one behind |
| **Found by** | A second calculation from the raw recordings |
| **Fixed in** | `7bc7f79` |

### DEF-32. The funnel could not show a win

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | The step `won` read 0, and it would have read 0 after a win too. The step `fought the boss` had 32 runs, and the table of fights had 33 |
| **Root cause** | The funnel read the states of the beats inside a run. The win screen comes after the run, and a siege boss fights without the state `boss_fight` |
| **Resolution** | `run_funnel` reads `fact_run`, `fact_boss_encounter` and `fact_stage`. A test wins a run |
| **Found by** | A second calculation from the raw recordings |
| **Fixed in** | `c6ca4e2` |

### DEF-33. The run button waited for ever

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Build and packaging |
| **Symptom** | When the download of DuckDB failed, the page said that DuckDB starts, and nothing came after it |
| **Root cause** | The library reports a failed start of its worker to nobody, so the promise never ended |
| **Resolution** | The page downloads the engine itself. It gives up when nothing arrives for 30 seconds, and says so. A Stop button ends any run |
| **Found by** | Test of the pages in a browser, with broken downloads |
| **Fixed in** | `10621db` |

### DEF-34. A time read as two numbers

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | An interval in the result of a reader's query showed as `0,0`, and a decimal inside a list was wrong |
| **Root cause** | The page turned each Arrow value into text with the rules of JavaScript |
| **Resolution** | `wasm.ts` reads each Arrow type and prints it as DuckDB does. A test compares 48 cases with the text of DuckDB |
| **Found by** | Test of the pages in a browser |
| **Fixed in** | `7eb5fee` |

### DEF-35. A deleted recording could come back

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | A delete that ran during the daily copy lost: the store got the recording again, until the next copy |
| **Root cause** | The copy read the list of deleted codes once, at its start |
| **Resolution** | The copy reads the list again before each write and before it confirms. A test deletes during a copy |
| **Found by** | Code review, with a recording made for it |
| **Fixed in** | `d875381` |

### DEF-36. A stranger's word could reach the public files

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | A recording made by hand could put its own words in a hero name, a map name or the debug data, and any number as its kills |
| **Root cause** | The copy accepted each value of 32 plain characters as a name, and had no range for a number |
| **Resolution** | A name must be in the contract or in the schema of the game, and a number inside the range of its field. A test sends such a recording. No stored recording had such a value |
| **Found by** | Code review, with a recording made for it |
| **Fixed in** | `fbc3bda` |

### DEF-37. The controls screen cut a run in two

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | A player who opened the controls screen from the pause menu and played on had two runs. No published run had this |
| **Root cause** | The reference file says that `controls` is outside a run. The game opens it from the title screen and from the pause menu, and goes back to the one it came from |
| **Resolution** | `run_pulse` puts the screen in the run when the state before it was in the run. A test opens it from both menus |
| **Found by** | Code review, against the source of the game |
| **Fixed in** | `faaff89` |

### DEF-38. A stranger's word could reach the public job log

| Field | Detail |
|---|---|
| **Severity** | High |
| **Category** | Data contract and schema |
| **Symptom** | A recording made by hand could put its own words in the log of the daily copy, as the name of a field |
| **Root cause** | The job printed the name of each field that the pipeline does not read |
| **Resolution** | The job prints how many there are in each object, and no name |
| **Found by** | Code review |
| **Fixed in** | `8e974f2` |

## What the log says

Four patterns come out of thirty-eight entries.

1. **Controls that always pass are invisible.** DEF-03, DEF-11 and DEF-15 all
   produced a green result over a check that tested less than it claimed. Each
   one needed something outside the check to notice.
2. **Some defects need the real path.** DEF-08 and DEF-09 survived a full test
   suite and appeared within minutes of a live capture. DEF-14 needed the path
   run twice, from two directories. DEF-16 needed two browsers at once, which
   no fixture and no test had ever arranged.
3. **Some defects need a second reader.** DEF-10, DEF-22 to DEF-26, DEF-28,
   DEF-29, DEF-31, DEF-32 and DEF-35 to DEF-38 passed every automated gate. Review caught them.
4. **A difference between two sources does not name the guilty one.** DEF-17
   blamed the game for a counter that was right. The two numbers counted
   different things. DEF-18 and DEF-19 have the same cause: an event read by its
   name, and never checked in the code that emits it.

The pipeline this repository builds applies the same three ideas to telemetry.
It reconciles its counts in public, it quarantines with a reason rather than
dropping, and it reports the sample size beside every percentile.
