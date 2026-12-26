import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, test } from "node:test";
import { clock, COUNT_STEPS, drawing, lanes, pixels, stateAt, stepLine, stretches, ticks, TIME_STEPS } from "../src/lib/play.ts";
import { duckdbCli, parseQueries, PLACES, runQuery, type Row } from "../src/lib/queries.ts";

test("a clock reads minutes and seconds, and never rounds up to a moment that is not there yet", () => {
  assert.deepEqual([0, 9.9, 59.96, 60, 754.2].map(clock), ["0:00", "0:09", "0:59", "1:00", "12:34"]);
});

test("ticks start at zero, stay inside the axis and stay under the limit", () => {
  assert.deepEqual(ticks(110.2, TIME_STEPS, 6), [0, 20, 40, 60, 80, 100]);
  assert.deepEqual(ticks(186, COUNT_STEPS, 4), [0, 50, 100, 150]);
  assert.deepEqual(ticks(0, COUNT_STEPS, 4), [0]);
  assert.ok(ticks(5_000_000, TIME_STEPS, 6).length <= 7);
});

test("neighbour rows with the same value become one stretch, and the last one reaches the end", () => {
  const rows = [{ x_s: 0, map: "forest" }, { x_s: 4, map: "forest" }, { x_s: 10, map: "castle" }, { x_s: 12, map: "forest" }];
  assert.deepEqual(stretches(rows, "map", 20), [
    { value: "forest", from: 0, to: 10 }, { value: "castle", from: 10, to: 12 }, { value: "forest", from: 12, to: 20 },
  ]);
  assert.deepEqual(stretches([], "map", 20), []);
});

test("a step line holds each value until the next one and ends at the end of the run", () => {
  const points = [{ x: 0, y: 0 }, { x: 5, y: 2 }, { x: 10, y: 4 }];
  assert.equal(stepLine(points, 20, 4), "M0 100H250V50H500V0H1000");
});

test("a step line of a run with no length or no value has no NaN", () => {
  assert.equal(stepLine([{ x: 0, y: 0 }], 0, 0), "M0 100H1000");
  assert.equal(stepLine([], 10, 4), "");
});

test("the state at a moment is the last row at or before it", () => {
  const track = [{ x: 0, kills: 0 }, { x: 5, kills: 3 }, { x: 9, kills: 4 }];
  assert.deepEqual([-1, 0, 4.9, 5, 100].map((x) => stateAt(track, x)?.kills), [0, 0, 0, 3, 4]);
  assert.equal(stateAt([], 3), undefined);
});

test("marks that are too close take another lane, and a free lane is used again", () => {
  assert.deepEqual(lanes([10, 12, 13, 30], 5), [0, 1, 2, 0]);
  assert.deepEqual(lanes([], 5), []);
});

test("a drawing falls back from the pose to the hero, and then to nothing", () => {
  const sheet = new Set(["crowking", "crowking_down", "minotaur", "dark_archer_down"]);
  assert.equal(drawing(sheet, "crowking", "beaten"), "crowking_down");
  assert.equal(drawing(sheet, "minotaur", "beaten"), "minotaur");
  assert.equal(drawing(sheet, "dark_archer", "standing"), null);
  assert.equal(drawing(sheet, "dark_archer", "portrait"), "dark_archer_down");
  assert.equal(drawing(sheet, "stormwyrm", "portrait"), null);
});

test("pixel rows become one path of whole squares", () => {
  assert.equal(pixels(["##.", "..#"]), "M0 0h2v1h-2zM2 1h1v1h-1z");
});

const SQL = parseQueries("play", readFileSync("src/queries/play.sql", "utf8"));
const home = mkdtempSync(join(tmpdir(), "flightdeck-play-"));
after(() => rmSync(home, { recursive: true, force: true }));

/** Write small relations as Parquet files and run the query `replay` over them. */
async function replayOf(tables: Record<string, string>): Promise<Row[]> {
  const copies = Object.entries(tables).map(([name, sql]) => `COPY (${sql}) TO '${join(home, name).replaceAll("\\", "/")}.parquet' (FORMAT PARQUET);`);
  await duckdbCli(["-no-init", "-c", copies.join("\n")]);
  return (await runQuery("play/replay", SQL.get("replay")!, home, duckdbCli)).rows;
}

const beat = (seq: number, from: number, to: number, phase: string, hp: number, kills: number) =>
  `('r', ${seq}, ${from}, ${to}, 'beat', NULL, NULL, ${from * 1000}, '${phase}', 'forest', ${hp}, ${kills})`;
const moment = (seq: number, t: number, name: string, kills: number) => `('r', ${seq}, ${t}, ${t}, 'moment', '${name}', NULL, 0, 'play', 'forest', 9, ${kills})`;
const tables = (outcome: string, rows: string[]) => ({
  run_scorecard: `SELECT 1 AS rank_by_kills, 'r' AS run_id, 'archer' AS character_key, '${outcome}' AS outcome`,
  fact_boss_encounter: "SELECT 'r' AS run_id, 0::BIGINT AS started_srv, 'crowking' AS boss_key, 'died' AS outcome LIMIT 0",
  run_replay: `SELECT * FROM (VALUES ${rows.join(", ")}) t(run_id, seq, t_s, t_end_s, row_kind, moment, detail, at_srv, phase, map_key, hp, kills_so_far)`,
});

test("the replay cuts a long pause to 5 seconds and keeps only the rows where a value changes", async () => {
  const rows = await replayOf(tables("left to menu", [
    beat(1, 0, 1, "play", 9, 0), beat(2, 1, 2, "play", 9, 0),
    beat(3, 2, 62, "pause", 9, 0), beat(4, 62, 102, "pause", 9, 0),
    beat(5, 102, 103, "play", 8, 0), beat(6, 103, 104, "play", 8, 0),
  ]));
  assert.deepEqual(rows.map((r) => [r.row_kind, r.x_s, r.phase, r.hp]), [
    ["track", 0, "play", 9], ["track", 2, "pause", 9], ["track", 7, "play", 8], ["moment", 9, null, 8],
  ]);
  assert.equal(rows.at(-1)!.story, "Left to the menu, alive");
});

test("kills of one tenth of a second are one row, and a death ends the run", async () => {
  const rows = await replayOf(tables("died", [
    beat(1, 0, 1, "play", 9, 0), moment(2, 0.501, "kill", 1), moment(3, 0.503, "kill", 2), moment(4, 0.8, "death", 2),
  ]));
  assert.deepEqual(rows.map((r) => [r.row_kind, r.x_s, r.kills, r.kills_here]), [["track", 0, 0, 0], ["track", 0.5, 2, 2], ["moment", 0.8, 2, null]]);
  assert.equal(rows.at(-1)!.story, "Died in the forest");
});

test("a kill just after the death still lies inside the run", async () => {
  const rows = await replayOf(tables("died", [
    beat(1, 0, 1, "play", 9, 0), moment(2, 0.5, "death", 0), moment(3, 1.4, "kill", 1),
  ]));
  const end = rows.at(-1)!;
  assert.deepEqual([end.story, end.x_s, end.kills], ["Died in the forest", 1.4, 1]);
  assert.ok(rows.every((r) => Number(r.x_s) <= 1.4));
});

test("a map without a name reads as not recorded", async () => {
  const rows = await replayOf(tables("left to menu", [beat(1, 0, 1, "play", 9, 0).replace("'forest'", "NULL")]));
  assert.deepEqual([rows[0]!.map_key, rows[0]!.place], ["not recorded", "Not recorded"]);
});

test("a run of an hour has about 600 steps, and keeps every kill", async () => {
  const long = tables("left to menu", [beat(1, 0, 3600, "boss", 9, 0)]);
  // One beat a second and one kill a second, because a pause or a gap of an hour is cut to 5 s.
  long.run_replay = `SELECT 'r' AS run_id, 2 * i + 1 AS seq, i AS t_s, i + 1 AS t_end_s, 'beat' AS row_kind, NULL::VARCHAR AS moment,
      NULL::VARCHAR AS detail, i * 1000 AS at_srv, 'play' AS phase, 'forest' AS map_key, 9 AS hp, i AS kills_so_far FROM range(3000) t(i)
    UNION ALL SELECT 'r', 2 * i + 2, i + 0.5, i + 0.5, 'moment', 'kill', 'crow', i * 1000 + 500, 'play', 'forest', 9, i + 1 FROM range(3000) t(i)`;
  const rows = await replayOf(long);
  assert.ok(rows.length <= 602, String(rows.length));
  assert.equal(rows.reduce((sum, r) => sum + Number(r.kills_here ?? 0), 0), 3000);
  assert.equal(rows.at(-1)!.kills, 3000);
});

test("two runs with the same rank keep one order in every engine", () => {
  for (const [name, sql] of SQL) for (const [order] of sql.matchAll(/ORDER BY[^)\n]*rank_by_kills\b[^)\n]*/g)) {
    assert.match(order, /rank_by_kills, run_id/, name);
  }
});

test("every replay in the data ends on the kills of its run, and no row lies past the end", async () => {
  const [runs, replay] = await Promise.all(["replay_runs", "replay"].map((n) => runQuery(`play/${n}`, SQL.get(n)!, PLACES.curated, duckdbCli)));
  for (const run of runs!.rows) {
    const own = replay!.rows.filter((r) => r.run_no === run.run_no);
    const end = own.at(-1)!;
    assert.equal(end.moment, "end");
    assert.equal(own.filter((r) => r.row_kind === "track").at(-1)!.kills, run.kills);
    assert.equal(end.kills, run.kills);
    assert.ok(own.every((r) => Number(r.x_s) <= Number(end.x_s)), `run ${run.run_no}`);
  }
});
