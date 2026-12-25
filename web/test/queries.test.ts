import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { rm } from "node:fs/promises";
import { cell, duckdbCli, loadQueries, parseQueries, type Places, type QueryError } from "../src/lib/queries.ts";

const root = mkdtempSync(join(tmpdir(), "flightdeck-queries-"));
const places: Places = { queries: root, curated: root };
const write = (name: string, sql: string) => writeFileSync(join(root, `${name}.sql`), sql);

before(async () => {
  const file = join(root, "runs.parquet").replaceAll("\\", "/");
  await duckdbCli(["-no-init", "-c", `COPY (SELECT 1 AS id, 2.50::DECIMAL(9,2) AS s, 7::HUGEINT AS big, 'x' AS name, NULL::INTEGER AS gone) TO '${file}' (FORMAT PARQUET)`]);
});
after(() => rm(root, { recursive: true, force: true }));

const failure = (kind: string, ...parts: RegExp[]) => (error: QueryError) => {
  assert.equal(error.kind, kind);
  for (const part of parts) assert.match(error.message, part);
  return true;
};

test("a file gives its queries by name, without the last semicolon", () => {
  const found = parseQueries("p", "-- About.\n\n-- name: a\nSELECT 1;\n\n-- name: b_2\n-- kept\nSELECT 2\n");
  assert.deepEqual([...found], [["a", "SELECT 1"], ["b_2", "-- kept\nSELECT 2"]]);
});

test("a file refuses SQL without a name, a name used twice and a bad name", () => {
  assert.throws(() => parseQueries("p", "SELECT 1\n-- name: a\nSELECT 1"), failure("bad-sql", /before the first name/));
  assert.throws(() => parseQueries("p", "-- name: a\nSELECT 1\n-- name: a\nSELECT 2"), failure("bad-sql", /"a"/));
  assert.throws(() => parseQueries("p", "-- name: Two words\nSELECT 1"), failure("bad-sql", /"Two words"/));
});

test("a query gives numbers for every numeric type, and null for no value", async () => {
  write("good", "-- name: all\nSELECT * FROM runs");
  const { all } = await loadQueries("good", places);
  assert.deepEqual(all!.rows, [{ id: 1, s: 2.5, big: 7, name: "x", gone: null }]);
  assert.deepEqual(all!.columns.filter((c) => c.numeric).map((c) => c.name), ["id", "s", "big", "gone"]);
  assert.equal(cell(all!, "s"), 2.5);
  assert.throws(() => cell(all!, "nope"), failure("bad-sql", /good\/all/, /Use one of: id, s, big/));
});

test("a relation with no Parquet file stops with its name and the fix", async () => {
  write("lost", "-- name: fights\nSELECT * FROM fact_fight");
  await assert.rejects(loadQueries("lost", places), failure("no-parquet", /lost\/fights/, /fact_fight\.parquet/, /demo\.sh build/));
});

test("a folder with no Parquet file stops with the fix", async () => {
  write("good", "-- name: all\nSELECT * FROM runs");
  await assert.rejects(loadQueries("good", { ...places, curated: join(root, "none") }), failure("no-parquet", /good\/all/, /demo\.sh build/));
});

test("SQL that fails stops with the query, the DuckDB message and the file", async () => {
  write("bad", "-- name: typo\nSELECT nope FROM runs");
  await assert.rejects(loadQueries("bad", places), failure("bad-sql", /bad\/typo/, /Binder Error/, /queries\/bad\.sql/));
});

test("a missing DuckDB command stops with the fix", async () => {
  write("good", "-- name: all\nSELECT * FROM runs");
  const missing = () => Promise.reject(Object.assign(new Error("spawn"), { code: "ENOENT" }));
  await assert.rejects(loadQueries("good", places, missing), failure("no-cli", /not on PATH/));
});

test("a missing file or name stops with what exists", async () => {
  await assert.rejects(loadQueries("nowhere", places), failure("no-file", /nowhere\.sql/));
  write("good", "-- name: all\nSELECT * FROM runs");
  const queries = await loadQueries("good", places);
  assert.throws(() => queries.other, failure("no-file", /use one of: all/));
});
