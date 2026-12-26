import assert from "node:assert/strict";
import { test } from "node:test";
import { GROUPS, grouped } from "../src/components/explore/relations.ts";
import { csv, fragment, matches, outcome, sqlIn } from "../src/lib/explore.ts";
import { loadQueries, PLACES, relations } from "../src/lib/queries.ts";

test("a link gives back the SQL it was made from", () => {
  for (const sql of ["SELECT 1", "SELECT '100% & more' AS \"a+b\"\n-- #2 = é 弓\nFROM fact_run;", "SELECT ')' || '?sql=x&sql=y'"]) {
    const link = fragment(sql);
    assert.match(link, /^#sql=[\w%+*.-]+$/, "a chat program can cut the link at another character");
    assert.equal(sqlIn(link), sql);
  }
});

test("a fragment with no SQL gives none", () => {
  for (const hash of ["", "#", "#tables", "#sql", "#sql=", "#sql=%20%0A"]) assert.equal(sqlIn(hash), undefined, hash);
});

test("a broken link does not throw", () => {
  assert.equal(sqlIn("#sql=SELECT+%E0%A4%A"), "SELECT \uFFFD%A");
});

test("CSV quotes a comma, a quote and a line end, and leaves a missing value empty", () => {
  const text = csv(["hero", "a \"b\""], [["archer, 1", 2.5], [null, true], ["two\nlines", -3], ["", false]]);
  assert.equal(text, 'hero,"a ""b"""\r\n"archer, 1",2.5\r\n,true\r\n"two\nlines",-3\r\n"",false\r\n');
});

test("CSV of no rows is the header", () => assert.equal(csv(["a"], []), "a\r\n"));

test("the filter wants every word, in any order and case", () => {
  const table = "fact_run One run of the game. kills INTEGER";
  for (const found of ["", "  ", "KILLS", "run fact", "integer kill"]) assert.ok(matches(found, table), found);
  assert.ok(!matches("run boss", table));
});

test("a table with no description is still in the list", () => {
  const list = grouped(["fact_run", "new_table"]);
  assert.deepEqual(list.map((g) => g.tables.map((t) => [t.name, Boolean(t.row)])), [[["fact_run", true]], [["new_table", false]]]);
});

test("every published table has one description, and each description has a table", async () => {
  const described = GROUPS.flatMap((g) => Object.keys(g.tables)).sort();
  assert.deepEqual(described, await relations(PLACES.curated), "Correct src/components/explore/relations.ts.");
});

test("every published table has a row count", async () => {
  const { row_counts } = await loadQueries("explore");
  assert.deepEqual(row_counts!.rows.map((r) => r.table_name), await relations(PLACES.curated), 'Add the table to "row_counts" in src/queries/explore.sql.');
});

test("the line above a result says what the page left out", () => {
  const size = { rows: 5, more: false, statements: 1 };
  assert.equal(outcome(size, 200), "This browser ran the query. Rows: 5.");
  assert.equal(outcome({ ...size, rows: 2537 }, 200), "This browser ran the query. Rows: 2,537. The table shows the first 200.");
  assert.equal(outcome({ ...size, rows: 100_000, more: true }, 200), "This browser stopped the query at 100,000 rows. The query has more. The table shows the first 200.");
  assert.equal(outcome({ ...size, statements: 2 }, 200), "This browser ran the query. Rows: 5. The SQL has 2 statements. The result is from the last one.");
});
