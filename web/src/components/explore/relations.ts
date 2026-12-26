/**
 * What one row of each published table is. The names, columns, types and row counts come
 * from the Parquet files. Only these sentences are typed, from the comments in pipeline/.
 */
interface Group {
  id: string;
  title: string;
  /** One sentence per table. The key is the name of the table. */
  tables: Record<string, string>;
}

export const GROUPS: Group[] = [
  {
    id: "play",
    title: "What happened in a run",
    tables: {
      fact_run: "One run: the hero, the time, the kills and how it ended.",
      fact_stage: "One stretch of a run on one map, and how it ended.",
      fact_boss_encounter: "One fight with a boss, and who won.",
      run_scorecard: "One run with its ranks: most kills, fastest kills, longest.",
      run_kill_events: "One kill, to the millisecond.",
      kill_bursts: "One group of kills with at most fifty milliseconds between them. Often one hit.",
      kill_streaks: "One group of kills with at most one second between them.",
      run_pulse: "One moment of a run, about one a second: health, kills, map and boss.",
      run_replay: "One moment or event of a run, in order, to draw the run on a time line.",
    },
  },
  {
    id: "totals",
    title: "Heroes, maps and bosses in total",
    tables: {
      home_facts: "One row for everything: records, runs, kills, faults.",
      game_summary: "One row for all runs: counts, averages and bests.",
      character_usage: "One hero: how often played, and the best run.",
      character_combat: "One hero: shots, misses, hits taken and kills for each minute.",
      hero_actions: "One weapon or ability of one hero, and how often it was used.",
      stage_progress: "One map in one game mode: how many runs reached it, and how they ended there.",
      boss_encounters_by_kind: "One boss: fights, defeats and deaths.",
      run_outcomes: "One way that a run can end, and how many did.",
      run_funnel: "One step from the start of a run to a win, and how many runs got there.",
      kill_group_summary: "The bursts or the streaks of one hero, in total.",
      kill_group_sizes: "One size of burst or streak, and how many had it.",
    },
  },
  {
    id: "versions",
    title: "Game versions compared",
    tables: {
      build_summary: "One version of the game: play time, deaths, bosses, errors and alarms.",
      build_hero_balance: "One hero in one version: kills, deaths and boss fights.",
      build_incidents: "One error or alarm in one version, and how often it occurred.",
    },
  },
  {
    id: "health",
    title: "Page loads, speed and faults",
    tables: {
      sessions: "One page load of the game: when it opened, where, and if it closed cleanly.",
      session_summary: "One page load: its health, kills, faults and ending.",
      session_context: "One page load in short, with its list of errors and alarms.",
      spans: "One part of a frame in one trace: how many milliseconds it took.",
      frame_time_by_span: "One part of a frame: its usual time and its slow times.",
      alarms_by_class: "One kind of alarm from the watchdog of the game.",
      error_report: "One error that the game did not catch, and where in the code.",
      incident_timeline: "One error or alarm, and the time since the one before.",
    },
  },
  {
    id: "checks",
    title: "Checks on the data",
    tables: {
      contract_reconciliation: "One row: records that arrived, passed and were refused, and if the sum is right.",
      quarantine: "One refused record, with the reason.",
      refused_by_reason: "One reason to refuse, and how many records it stopped.",
      unknown_values: "One value that the contract does not know, from a record that was kept.",
      kill_reconciliation: "One run: the kill counter on the screen against the event log.",
      clock_skew: "One kind of address the game ran on: how far the clocks of page and server differ.",
      srv_gaps: "One silence of more than three seconds between two records.",
      gap_explained: "One explanation for a silence, and how many it covers.",
      loss_accounting: "One row: events received, and events lost on the way.",
      dimension_coverage: "One list of game values, such as maps, and which of them nobody has met.",
      warehouse_manifest: "One row: how much data there is, and when the newest record arrived.",
      fetch_status: "One row: when recordings last came in from the game server.",
    },
  },
  {
    id: "reference",
    title: "Reference lists and their history",
    tables: {
      dim_map: "One map, with its description.",
      reference_history: "One version of the description of a hero, boss or map.",
      app_state_history: "One version of a game state, and if it counts as play time.",
      contract_cap_history: "One version of a limit in the contract.",
      reference_governance: "One reference list: how many entries, and how many changes.",
    },
  },
];

/** The tables of one heading. `row` says what a row is, when that is known. */
export interface Listing {
  id: string;
  title: string;
  tables: { name: string; row?: string }[];
}

/** Put each published table under its heading. A table with no description goes last. */
export function grouped(published: string[]): Listing[] {
  const known = new Set(GROUPS.flatMap((g) => Object.keys(g.tables)));
  const listed = GROUPS.map(({ id, title, tables }) => ({
    id, title, tables: Object.entries(tables).filter(([name]) => published.includes(name)).map(([name, row]) => ({ name, row })),
  }));
  const rest = { id: "other", title: "Other tables", tables: published.filter((name) => !known.has(name)).map((name) => ({ name })) };
  return [...listed, rest].filter((g) => g.tables.length > 0);
}
