import assert from "node:assert/strict";
import { mkdtempSync, readFileSync } from "node:fs";
import { rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, test } from "node:test";
import { duckdbCli, loadQueries, PLACES, type Query } from "../src/lib/queries.ts";
import { barScale, barWidth, lanes } from "../src/lib/tuning.ts";

const RELATIONS = ["build_summary", "build_hero_balance", "build_incidents", "boss_encounters_by_kind", "fact_boss_encounter", "home_facts"] as const;
type Data = Partial<Record<(typeof RELATIONS)[number], string>>;
const folders: string[] = [];
after(() => Promise.all(folders.map((f) => rm(f, { recursive: true, force: true }))));

/** The queries of the page over made-up rows. Each value of `data` is a SELECT; a relation without one is empty. */
async function over(data: Data): Promise<Record<string, Query>> {
  const folder = mkdtempSync(join(tmpdir(), "flightdeck-tuning-"));
  folders.push(folder);
  const path = (dir: string, name: string) => `'${join(dir, `${name}.parquet`).replaceAll("\\", "/")}'`;
  const sql = RELATIONS.map((name) => `
    CREATE TABLE ${name} AS FROM read_parquet(${path(PLACES.curated, name)}) LIMIT 0;
    ${data[name] ? `INSERT INTO ${name} BY NAME ${data[name]};` : ""}
    COPY ${name} TO ${path(folder, name)} (FORMAT PARQUET);`).join("\n");
  await duckdbCli(["-no-init", "-bail", "-c", sql]);
  return loadQueries("tuning", { ...PLACES, curated: folder });
}

const version = (build: string, seq: number, runs: number, fights = 0) =>
  `SELECT '${build}' AS build, ${seq} AS build_seq, 0 AS first_srv, ${runs} AS runs, 1.5 AS minutes_played, 0 AS deaths,
    ${fights} AS boss_encounters, 0 AS boss_defeated, 0 AS errors, 0 AS self_tests, 1 AS alarms, 1 AS page_loads`;
const hero = (build: string, name: string, runs: number) =>
  `SELECT '${build}' AS build, 1 AS build_seq, '${name}' AS character_key, ${runs} AS runs, 1.0 AS minutes_played,
    0 AS deaths, 0 AS boss_encounters, 0 AS boss_defeated`;
const fight = (boss: string, id: number, outcome: string, seconds: number) =>
  `SELECT '${boss}' AS boss_key, 'e${id}' AS encounter_id, ${id} AS started_srv, '${outcome}' AS outcome, ${seconds} AS sim_active_s`;
const all = (...rows: string[]) => rows.join(" UNION ALL ");

test("an empty warehouse gives headlines and no rows", async () => {
  const q = await over({});
  assert.equal(q.opening!.rows[0]!.headline, "No recordings yet");
  assert.equal(q.bosses_headline!.rows[0]!.headline, "No boss fight yet");
  assert.equal(q.faults_headline!.rows[0]!.headline, "No error and no alarm");
  for (const name of ["play", "versions", "heroes", "heroes_headline", "hero_versions", "bosses", "fight_lengths", "faults"]) {
    assert.equal(q[name]!.rows.length, 0, name);
  }
});

test("the opening counts named versions apart from recordings that name none", async () => {
  const headline = async (...rows: string[]) => (await over({ build_summary: all(...rows) })).opening!.rows[0]!.headline;
  const old = version("before versions", 1, 3);
  assert.equal(await headline(old), "One group of recordings, so nothing to compare");
  assert.equal(await headline(old, version("no hello record", 2, 0)), "No recording names its version");
  assert.equal(await headline(old, version("1.0", 2, 1)), "1 version, and recordings that name none");
  assert.equal(await headline(version("1.0", 1, 1), version("1.1", 2, 1)), "2 versions");
});

test("errors without a published text are not one fault", async () => {
  const fault = (what: string, times: number) => `SELECT 'a' AS build, 1 AS build_seq, 'error' AS incident, '${what}' AS what, NULL AS location, false AS self_test, ${times} AS times, 1 AS page_loads`;
  const headline = async (...rows: string[]) => (await over({ build_incidents: all(...rows) })).faults_headline!.rows[0]!.headline;
  assert.equal(await headline(fault("Error: x", 2), fault("Error: y", 1)), "2 different faults, seen 3 times");
  assert.equal(await headline(fault("Error: x", 2), fault("withheld", 5)), "1 known fault, and 5 errors with no published text");
  assert.equal(await headline(fault("withheld", 1)), "1 error with no published text");
});

test("the author's own test error is in the list and not in a count", async () => {
  const incident = (what: string, selfTest: boolean) => `SELECT 'a' AS build, 1 AS build_seq, 'error' AS incident, '${what}' AS what, ${selfTest} AS self_test, 1 AS times, 1 AS page_loads`;
  const q = await over({
    build_summary: version("a", 1, 1).replace("0 AS errors, 0 AS self_tests", "2 AS errors, 1 AS self_tests"),
    build_incidents: all(incident("Error: x", false), incident("Error: test", true)),
  });
  assert.equal(q.faults_headline!.rows[0]!.headline, "1 fault, seen once");
  assert.equal(q.faults_headline!.rows[0]!.errors_text, "1 error");
  assert.equal(q.versions!.rows[0]!.errors, 1);
  assert.deepEqual(q.faults!.rows.map((r) => [r.what, r.kind]), [["Error: test", "deliberate test"], ["Error: x", "error"]]);
});

test("a sample is too few until it reaches the minimum", async () => {
  const q = await over({ build_summary: all(version("a", 1, 9, 10), version("b", 2, 10, 9), version("c", 3, 0)) });
  assert.deepEqual(q.versions!.rows.map((r) => [r.run_sample, r.fight_sample]), [["too few", "enough"], ["enough", "too few"], ["none", "none"]]);
});

test("one is singular and none is a phrase", async () => {
  const q = await over({ build_summary: all(version("a", 1, 1, 1), version("b", 2, 0)) });
  assert.deepEqual(q.play!.rows.map((r) => r.runs_text), ["1 run", "0 runs"]);
  assert.deepEqual(q.versions!.rows.map((r) => [r.deaths_of, r.defeated_of, r.alarms_text]),
    [["0 of 1 run", "0 of 1 fight", "and 1 alarm"], ["no runs", "no fights", "and 1 alarm"]]);
});

test("a hero nobody played is listed, and a version without the hero is named in one sentence", async () => {
  const q = await over({
    build_summary: all(version("a", 1, 2), version("b", 2, 1), version("c", 3, 0)),
    build_hero_balance: all(hero("every build", "archer", 2), hero("every build", "knight", 0), hero("a", "archer", 2)),
  });
  assert.deepEqual(q.heroes!.rows.map((r) => [r.hero, r.deaths_of]), [["archer", "0 of 2 runs"], ["knight", "no runs yet"]]);
  assert.deepEqual(q.hero_versions!.rows.map((r) => [r.hero, r.build, r.runs, r.deaths_of]), [["archer", "a", 2, "0 of 2 runs"]]);
  assert.deepEqual(q.hero_versions_absent!.rows, [{ sentence: "Not played: archer in b." }]);
  assert.equal(q.heroes_headline!.rows[0]!.headline, "0 of 2 heroes have 10 runs or more");
});

test("an unresolved fight counts as a fight and has no length", async () => {
  const q = await over({
    boss_encounters_by_kind: "SELECT 'ice_king' AS boss_key, false AS in_contract, 3 AS encounters, 1 AS defeated, 1 AS died, 1 AS unresolved",
    fact_boss_encounter: all(fight("ice_king", 1, "defeated", 10), fight("ice_king", 2, "died", 30), fight("ice_king", 3, "unresolved", 300)),
  });
  const { boss, about, fights, boss_won_pct, hero_won_pct, unresolved, median_s, longest_text } = q.bosses!.rows[0]!;
  assert.deepEqual([boss, about, fights, boss_won_pct, hero_won_pct, unresolved, median_s, longest_text],
    ["ice king", "not in the contract", 3, 33.3, 33.3, 1, 20, "longest 30 s"]);
  assert.deepEqual(q.fight_lengths!.rows.map((r) => [r.winner, r.from_s, r.to_s, r.place]), [["hero", 10, 15, 1], ["boss", 30, 35, 1]]);
  assert.deepEqual(q.fight_lengths!.rows.map((r) => r.length_text), ["10 to 15 s", "30 to 35 s"]);
});

test("fights of about the same length stand on each other, and long fights make the steps longer", async () => {
  const lengths = async (...seconds: number[]) => {
    const q = await over({ fact_boss_encounter: all(...seconds.map((s, i) => fight("minotaur", i, "died", s))) });
    return q.fight_lengths!.rows.map((r) => [r.from_s, r.to_s, r.place]);
  };
  assert.deepEqual(await lengths(11, 14.9, 15), [[10, 15, 1], [10, 15, 2], [15, 20, 1]]);
  assert.deepEqual(await lengths(100, 110), [[100, 110, 1], [110, 120, 1]]);
  assert.deepEqual(await lengths(9000), [[9000, 9600, 1]]);
});

test("one very long fight goes in the last step and does not stretch the others", async () => {
  const q = await over({ fact_boss_encounter: all(...[...Array(19).fill(12), 700].map((s, i) => fight("minotaur", i, "died", s))) });
  assert.deepEqual(q.fight_lengths!.rows.slice(-2).map((r) => [r.from_s, r.to_s, r.length_text, r.place]), [[10, 15, "10 to 15 s", 19], [100, 105, "100 s or more", 1]]);
});

test("each boss gets a lane as high as its largest pile", () => {
  const rows = [{ boss: "a", place: 1 }, { boss: "a", place: 3 }, { boss: "b", place: 1 }];
  assert.deepEqual(lanes(rows), { floors: [{ boss: "b", floor: 0 }, { boss: "a", floor: 2 }], height: 5 });
  assert.deepEqual(lanes([]), { floors: [], height: 0 });
});

test("every query uses the minimum and the limits of the rule", async () => {
  const { rule } = await loadQueries("tuning");
  const sql = readFileSync(join(PLACES.queries, "tuning.sql"), "utf8");
  const used = [...sql.matchAll(/(\d+) (?:AS|--) (min_\w+|newest_\w+)/g)];
  for (const [, value, name] of used) assert.equal(Number(value), rule!.rows[0]![name!], name);
  for (const name of Object.keys(rule!.rows[0]!)) assert.ok(used.filter((u) => u[2] === name).length > 1, `${name} is in no other query`);
});

test("a bar is a share of 100, or of the largest rate", () => {
  const rates: Query = { id: "t/r", sql: "", columns: [], rows: [{ r: 20 }, { r: null }, { r: 40 }] };
  assert.equal(barScale(rates, "r", "rate"), 40);
  assert.equal(barScale(rates, "r", "share"), 100);
  assert.equal(barScale({ ...rates, rows: [] }, "r", "rate"), 0);
  assert.equal(barWidth(20, 40), "50.0%");
  assert.equal(barWidth(0, 0), "0.0%");
  assert.equal(barWidth(120, 100), "100.0%");
});
