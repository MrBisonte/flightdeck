/** The queries of /trust on small tables made for the test, one row per case. */
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync } from "node:fs";
import { rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { duckdbCli, loadQueries, parseQueries, PLACES, runQuery } from "../src/lib/queries.ts";

const curated = mkdtempSync(join(tmpdir(), "flightdeck-trust-"));
const queries = parseQueries("trust", readFileSync("src/queries/trust.sql", "utf8"));
const run = (name: string) => runQuery(`trust/${name}`, queries.get(name)!, curated, duckdbCli);
const publish = (name: string, select: string) =>
  duckdbCli(["-no-init", "-c", `COPY (${select}) TO '${join(curated, name).replaceAll("\\", "/")}.parquet' (FORMAT PARQUET)`]);

before(async () => {
  await publish("sessions", `SELECT * FROM (VALUES
    ('a', 1, 1000::BIGINT, 990::BIGINT, 400000::BIGINT, 'local'), ('a', 2, 900000, 899990, NULL, 'local'),
    ('a', 3, 999000, 998990, NULL, 'local'), ('b', 1, 5000, 4000, NULL, 'elsewhere'),
    ('b', 2, 9000, 10000, NULL, 'elsewhere')
  ) t (session_id, page_load_seq, hello_srv, hello_wall, bye_srv, origin_kind)`);
  await publish("srv_gaps", `SELECT * FROM (VALUES
    ('a', 0::BIGINT, 60000::BIGINT, 60.0::DOUBLE, 'hidden', 'hidden'),
    ('a', 65000, 70000, 5.0, 'hidden', 'hidden'),
    ('a', 20000, 80000, 60.0, 'hidden', 'visible'),
    ('a', 400000, 900000, 500.0, NULL, NULL),
    ('a', 949000, 999000, 50.0, 'visible', NULL),
    ('b', 400000, 900000, 500.0, 'visible', NULL),
    ('b', 1000, 990000, 7200.0, NULL, NULL)
  ) t (session_id, prev_srv, srv, gap_s, prev_vis, vis)`);
  await publish("home_facts", "SELECT 7 AS gaps, 3 AS unexplained_gaps");
  await publish("refused_by_reason", `SELECT * FROM (VALUES
    ('srv_missing', 'landed', 2, 0.2), ('a_rule_of_tomorrow', 'landed', 1, 0.1)
  ) t (reason, relation, records, landed_pct)`);
  await publish("clock_skew", `SELECT * FROM (VALUES ('local', 3::BIGINT, 7200000::BIGINT), ('elsewhere', -10800000, 1000)) t (origin_kind, skew_min_ms, skew_max_ms)`);
  await publish("loss_accounting", "SELECT NULL::DOUBLE AS events_received, NULL::DOUBLE AS events_lost_by_id_gap, NULL::BIGINT AS peak_events_in_one_beat, 400::BIGINT AS cap_events_per_beat, NULL::DOUBLE AS peak_pct_of_cap");
  await publish("kill_reconciliation", "SELECT * FROM (VALUES (1200, 1200, true), (3, 4, false)) t (counter_kills, event_kills, agrees)");
  await publish("fetch_status", "SELECT NULL::TIMESTAMPTZ AS last_success_at, NULL::INTEGER AS recordings_copied, NULL::INTEGER AS recordings_refused");
  await publish("fact_run", "SELECT 'r' AS run_id, 'archer' AS character_key, 0 AS kill_events, 0.0 AS duration_s, 0.0 AS sim_active_s, 0::BIGINT AS started_srv WHERE false");
  await publish("run_pulse", "SELECT 'r' AS run_id, 0::BIGINT AS srv, 0.0 AS played_s, 0.0 AS held_s WHERE false");
});
after(() => rm(curated, { recursive: true, force: true }));

test("a silence has one cause, and an unknown tab state alone explains nothing", async () => {
  const { rows } = await run("silences");
  assert.deepEqual(rows.map((r) => r.silences), [3, 2, 1, 1], "a page that opens after a page that said no goodbye explains nothing");
  assert.deepEqual(rows[0], { cause: "No explanation", silences: 3, under_half_a_minute: 0, about_a_minute: 1, up_to_ten_minutes: 1, up_to_an_hour: 0, over_an_hour: 1, longest: "2.0 h" });
  for (const r of rows) {
    const cells = ["under_half_a_minute", "about_a_minute", "up_to_ten_minutes", "up_to_an_hour", "over_an_hour"].map((c) => Number(r[c]));
    assert.equal(cells.reduce((a, b) => a + b), r.silences, String(r.cause));
  }
});

test("the sentence says how many silences stay open", async () => {
  const [total] = (await run("silence_total")).rows;
  assert.equal(total!.silences, 7);
  assert.match(String(total!.open_question), /^3 have no explanation/);
});

test("the chart and the pipeline count the same silences", async () => {
  const { silences } = await loadQueries("trust");
  const facts = await runQuery("trust/facts", "SELECT gaps, unexplained_gaps FROM home_facts", PLACES.curated, duckdbCli);
  assert.equal(silences!.rows.reduce((sum, r) => sum + Number(r.silences), 0), facts.rows[0]!.gaps);
  assert.equal(silences!.rows[0]!.silences, facts.rows[0]!.unexplained_gaps);
});

test("a refusal reason that the page does not know still gets a sentence", async () => {
  const { rows } = await run("refusals");
  assert.match(String(rows[0]!.why), /no arrival time/);
  assert.match(String(rows[1]!.why), /does not describe yet/);
});

test("a clock ahead and a clock behind do not cancel, and the difference has a unit", async () => {
  const { rows } = await run("skew");
  assert.deepEqual(rows.map((r) => [r.game_served_from, r.usual, r.largest]),
    [["A local test server", "10 ms", "2.0 hours"], ["An address that is not in the list", "1.0 s", "3.0 hours"]]);
});

test("the two counts of crows stand side by side, and a difference is not hidden", async () => {
  assert.deepEqual((await run("counter")).rows, [{ sum: "1,203 on the screen ≠ 1,204 in the events", runs: 2, equal_runs: 1 }]);
});

test("a build with no event, no run and no copy still answers", async () => {
  assert.deepEqual((await run("losses")).rows, [{ received: 0, lost_events: 0, lost_word: "events are missing" }]);
  assert.equal((await run("busiest")).rows.length, 0);
  assert.match(String((await run("copy_job")).rows[0]!.last_copy), /no copy from the game server/);
  assert.equal((await run("one_run")).rows.length, 0);
  assert.equal((await run("clock_lanes")).rows.length, 0);
});
