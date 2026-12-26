---
title: The game
sql:
  game_summary: ./data/curated/game_summary.parquet
  character_usage: ./data/curated/character_usage.parquet
  boss_encounters_by_kind: ./data/curated/boss_encounters_by_kind.parquet
  run_outcomes: ./data/curated/run_outcomes.parquet
  fact_run: ./data/curated/fact_run.parquet
---

# The game

The other pages ask whether the data is sound. This page asks what happened in
the game. Same Parquet, different grain.

<div class="only-engineering">

Every number here is the result of a query, and its SQL syntax sits above its
result for transparency. There are no hardcoded values typed into the text.

</div>
<div class="only-dashboard">

Every number here is the result of a query. The queries are hidden in this view.
Switch to Engineering, top right, to read the SQL above each result.

</div>

## 1. A run is not a page load

A page load opens when the browser loads the game and closes when it unloads.
A run starts when the player enters gameplay and ends when they leave it. One
page load can hold several runs, so the two grains give different answers to
the same question.

```sql echo id=summary
SELECT runs::INTEGER              AS runs,
       characters_played::INTEGER AS characters,
       maps_played::INTEGER       AS maps,
       total_sim_s,
       avg_run_wall_s,
       avg_run_sim_s,
       max_run_wall_s,
       min_kills::INTEGER         AS min_crows,
       max_kills::INTEGER         AS max_crows,
       avg_kills           AS avg_crows
FROM game_summary
```

```js
const g = summary.get(0);
display(html`<div class="grid grid-cols-3">
  <div class="card"><h2>Runs recorded</h2><span class="big">${g.runs}</span></div>
  <div class="card"><h2>Characters played</h2><span class="big">${g.characters}</span></div>
  <div class="card"><h2>Maps visited</h2><span class="big">${g.maps}</span></div>
</div>`);
```

## 2. How long is a run?

A run has two durations, and they differ by design. Wall time counts every second
of the run. Play time is what the clock of the game gained. That excludes the
talent tree, the pause overlay, the stage transitions and a background tab. A
beat without that clock counts when `app_states.csv` says that its state is play.

```js
display(html`<div class="grid grid-cols-3">
  <div class="card"><h2>Average run, wall</h2><span class="big">${g.avg_run_wall_s}s</span></div>
  <div class="card"><h2>Average run, playing</h2><span class="big">${g.avg_run_sim_s}s</span></div>
  <div class="card"><h2>Longest run, wall</h2><span class="big">${g.max_run_wall_s}s</span></div>
</div>`);
```

```sql echo id=runs
SELECT run_id,
       -- A short label for the axis, with the day and time of the recording. Two
       -- recordings both have a first load and a first run.
       substr(session_id, 6, 5) || ' ' || replace(substr(session_id, 12, 5), '-', ':')
         || ' · load ' || page_load_seq || ' · run ' || run_seq AS run,
       character_key   AS character,
       first_map,
       maps_visited::INTEGER AS maps,
       duration_s      AS wall_s,
       sim_active_s    AS playing_s,
       kill_events::INTEGER AS kills,
       outcome
FROM fact_run
ORDER BY started_srv
```

```js
display(Plot.plot({
  height: 40 + 18 * runs.numRows,
  marginLeft: 200,
  x: {label: "seconds of play", grid: true},
  y: {label: null},
  marks: [
    Plot.barX(runs, {y: "run", x: "playing_s", fill: "var(--amber)", sort: {y: "-x"}}),
    Plot.ruleX([0])
  ]
}));
```

The bar is time with the clock running. The table adds the wall time of each run.
The difference is menus, pauses, cutscenes, time in a background tab and time when
the computer slept. One night of sleep can make a run hours long on the wall.

```js
display(Inputs.table(runs, {rows: 12}));
```

## 3. Which characters get played?

The table lists every documented character, including the ones nobody chose.
That is a left join from the reference data, so an unplayed character shows as
a zero rather than vanishing.

```sql echo id=chars
SELECT character_key AS character,
       description,
       runs::INTEGER AS runs,
       sim_active_s  AS playing_s,
       best_kills::INTEGER AS best_crows,
       avg_kills           AS avg_crows
FROM character_usage
```

```js
display(Plot.plot({
  height: 200,
  marginLeft: 90,
  x: {label: "seconds played", grid: true},
  y: {label: null},
  marks: [
    Plot.barX(chars, {y: "character", x: "playing_s", fill: "var(--amber)", sort: {y: "-x"}}),
    Plot.ruleX([0])
  ]
}));
```

```js
display(Inputs.table(chars));
```

## 4. How do the boss fights end?

The game emits `BOSS_DEATH_START` when a boss falls. The pipeline places that
event inside the fight it belongs to and calls the fight `defeated`. An earlier
version of this page said the game records no defeat. That was wrong. The event
was in the log, and the pipeline did not read it.

```sql echo id=bosses
SELECT boss_key AS boss,
       description,
       encounters::INTEGER AS encounters,
       defeated::INTEGER   AS defeated,
       died::INTEGER       AS died,
       unresolved::INTEGER AS unresolved
FROM boss_encounters_by_kind
```

```js
display(Inputs.table(bosses));
```

```js
const totals = bosses.toArray?.() ?? Array.from(bosses);
const sum = (k) => totals.reduce((a, r) => a + Number(r[k] ?? 0), 0);
display(html`<div class="grid grid-cols-3">
  <div class="card"><h2>Boss fights</h2><span class="big">${sum("encounters")}</span></div>
  <div class="card"><h2>Boss defeated</h2><span class="big">${sum("defeated")}</span></div>
  <div class="card"><h2>Player died</h2><span class="big">${sum("died")}</span></div>
</div>`);
```

The three cards are totals of three columns in the table above, so they add no
new data.

## 5. How do runs end?

```sql echo id=outcomes
SELECT outcome,
       runs::INTEGER AS runs,
       avg_wall_s,
       avg_sim_s,
       best_kills::INTEGER AS best_crows
FROM run_outcomes
```

```js
display(Inputs.table(outcomes));
```

An unresolved run is one where the page load ended before the player left
gameplay. The run was real. Its ending was never recorded, so the pipeline
declines to guess one.

## What this page cannot tell you

The sample is small, and the cards above count it. Read the shapes, not the
averages.

One limit comes from the pipeline rather than the sample size. No table has a
row per stage yet. A run that walks three maps reports the span it covered, not
a row per map.
