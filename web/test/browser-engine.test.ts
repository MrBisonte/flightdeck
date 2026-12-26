import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { after, before, test } from "node:test";
import type { Value } from "../src/lib/format.ts";
import { duckdbCli, parseQueries, PLACES, relations, runQuery, type Query, type Row } from "../src/lib/queries.ts";
import type { Job } from "./wasm-child.ts";

const home = mkdtempSync(join(tmpdir(), "flightdeck-home-"));
const cache = join(home, ".duckdb/extensions/extensions.duckdb.org");
/** Values that no page has. For each, DuckDB's own text is what a reader must see. */
const TYPES = [
  "INTERVAL 4 SECOND", "INTERVAL '14 months 3 days 01:02:03.5'", "INTERVAL (-90) MINUTE", "INTERVAL (-1) DAY", "INTERVAL (-13) MONTH", "INTERVAL 0 DAY", "INTERVAL 100 HOUR",
  "TIME '10:11:12.5'", "TIME '00:00:00'", "DATE '2020-01-02'", "'infinity'::DATE", "DATE '0044-03-15 (BC)'", "DATE '12020-01-02'",
  "TIMESTAMP '2020-01-02 03:04:05.678901'", "TIMESTAMP '1969-12-31 23:59:59.5'", "'2020-01-02 03:04:05.678901234'::TIMESTAMP_NS", "'2020-01-02 03:04:05'::TIMESTAMP_S",
  "'2020-01-02 03:04:05.5'::TIMESTAMP_MS", "TIMESTAMP '2020-01-02 03:04:05'", "'-infinity'::TIMESTAMP", "TIMESTAMP '0044-03-15 (BC) 01:02:03'", "'2020-01-02 03:04:05+00'::TIMESTAMPTZ",
  "123456789012345678.12::DECIMAL(38,2)", "-123456789012345678.12::DECIMAL(38,2)", "170141183460469231731687303715884105727::HUGEINT", "9007199254740993", "18446744073709551615::UBIGINT",
  "[1, NULL, 3]", "['a', 'a, b', '', 'NULL', ' x', 'it''s', 'x:y', NULL]", "[[1], [2, 3], []]", "[1, 2]::INT[2]", "[DATE '2020-01-02']", "[TIMESTAMP '2020-01-02 03:04:05']", "[INTERVAL 1 DAY, INTERVAL 1 SECOND]", "[true, false]",
  "[9007199254740993]", "[count(*)]", "{'a': 1, 'b': 'x', 'c d': NULL}", "{'d': TIME '01:02:03', 'l': ['p']}", "MAP {'a': 1, 'b c': 2}", "MAP {1: [2, 3]}", "union_value(n := 7)::VARCHAR",
  "'\\xAA\\x01b\\x27'::BLOB", "['\\xAA'::BLOB]", "'x'::ENUM('x', 'y')", "['y'::ENUM('x', 'y')]", "'00000000-0000-0000-0000-000000000001'::UUID", "'a,b é'", "'{\"a\": 1}'",
];
const files = (dir: string) => readdirSync(dir, { recursive: true, withFileTypes: true }).filter((f) => f.isFile()).map((f) => f.name);

/** Texts with more than one statement, or with semicolons that end none. */
const SPLITS = [
  { sql: "SELECT 1", parts: ["SELECT 1"] },
  { sql: "SELECT 'é;弓' AS a; -- b;c\nSELECT $$;$$ /* ; */ ;; -- end;", parts: ["SELECT 'é;弓' AS a", " -- b;c\nSELECT $$;$$ /* ; */ "] },
  { sql: "-- only a comment;", parts: [] },
  { sql: " ; ", parts: [] },
];

let cli: Query[] = [];
let wasm: { id: string; rows?: Row[]; statements?: string[]; error?: string }[] = [];

before(async () => {
  const names = await relations(PLACES.curated);
  assert.ok(names.length > 0, "warehouse/curated is empty. Run ./demo.sh build first.");
  const pages = readdirSync(PLACES.queries).map((f) => basename(f, ".sql"));
  const queries = pages.flatMap((p) => [...parseQueries(p, readFileSync(join(PLACES.queries, `${p}.sql`), "utf8"))].map(([name, sql]) => ({ id: `${p}/${name}`, sql })));
  // count(COLUMNS(*)) reads every column, so it reads all of every file.
  queries.push(...names.map((n) => ({ id: `file/${n}`, sql: `SELECT count(COLUMNS(*)) FROM "${n}"` })));
  // Last, because a reader's own SQL can replace a published view. Each step follows the one before.
  const reader: Job["queries"] = [
    { id: "reader/table", sql: "DROP VIEW fact_run; CREATE TABLE fact_run AS SELECT 1 AS x" },
    { id: "reader/after_table", sql: "SELECT count(run_id) AS n FROM fact_run", remake: "fact_run" },
    { id: "reader/schema", sql: "CREATE SCHEMA mine; CREATE TABLE mine.fact_run AS SELECT 1 AS x" },
    { id: "reader/after_schema", sql: "SELECT count(run_id) AS n FROM fact_run", remake: "fact_run" },
    { id: "reader/view", sql: "CREATE OR REPLACE VIEW fact_run AS SELECT 1 AS x" },
    { id: "reader/after_view", sql: "SELECT count(run_id) AS n FROM fact_run", remake: "fact_run" },
  ];
  reader.push(...TYPES.map((type) => ({ id: `type/${type}`, sql: `SELECT v, v::VARCHAR AS text FROM (SELECT ${type} AS v)` })));
  reader.push({ id: "numbers", sql: "SELECT 5::BIGINT AS a, 1.50 AS b, sum(2) AS c, 0.1::FLOAT AS d, 0.1::DOUBLE AS e, true AS f, NULL AS g, [1.50] AS h, union_value(n := 7) AS i, -0.05 AS j, 'inf'::DOUBLE AS k" });
  reader.push(...SPLITS.map(({ sql }) => ({ id: `split/${sql}`, sql })));
  cli = await Promise.all(queries.map(({ id, sql }) => runQuery(id, sql, PLACES.curated, duckdbCli)));

  // The engine finds our copy of its Parquet reader here, so it downloads none.
  cpSync("public/duckdb-extensions", cache, { recursive: true });
  const job: Job = { curated: PLACES.curated, relations: names, queries: [...queries, ...reader] };
  const child = spawnSync(process.execPath, ["test/wasm-child.ts"], {
    input: JSON.stringify(job), encoding: "utf8", maxBuffer: 1 << 28, env: { ...process.env, HOME: home, USERPROFILE: home },
  });
  assert.equal(child.status, 0, child.stderr);
  wasm = JSON.parse(child.stdout);
});
after(() => rmSync(home, { recursive: true, force: true }));

const same = (a: Value | undefined, b: Value | undefined): boolean =>
  typeof a === "number" && typeof b === "number" ? Math.abs(a - b) <= 1e-9 * Math.max(1, Math.abs(a)) : a === b;

function compare(prefix: (id: string) => boolean): void {
  const wanted = cli.filter((q) => prefix(q.id));
  assert.ok(wanted.length > 0);
  for (const { id, rows, columns } of wanted) {
    const other = wasm.find((q) => q.id === id);
    assert.ok(other?.rows, `${id} fails in the browser engine: ${other?.error}`);
    assert.equal(other.rows.length, rows.length, `${id} gives another number of rows in the browser engine`);
    rows.forEach((row, i) => columns.forEach(({ name }) => {
      assert.ok(same(row[name], other.rows![i]![name]), `${id}, row ${i}, ${name}: the page has ${row[name]}, the browser engine gives ${other.rows![i]![name]}`);
    }));
  }
}

test("the browser engine reads every published Parquet file", () => compare((id) => id.startsWith("file/")));

test("every query of every page gives the same rows in the browser engine", () => compare((id) => !id.startsWith("file/")));

test("a reader who replaced a published table gets it back in the next query", () => {
  const { runs } = cli.find((q) => q.id === "home/run_total")!.rows[0]!;
  for (const id of ["reader/after_table", "reader/after_schema", "reader/after_view"]) assert.deepEqual(wasm.find((q) => q.id === id)?.rows, [{ n: runs }]);
});

test("a value of any type reads as DuckDB prints it", () => {
  for (const type of TYPES) {
    const found = wasm.find((q) => q.id === `type/${type}`);
    assert.ok(found?.rows, `${type}: ${found?.error}`);
    assert.equal(String(found.rows[0]!.v), found.rows[0]!.text, type);
  }
});

test("a number stays a number, and a decimal inside a list is not garbage", () => {
  assert.deepEqual(wasm.find((q) => q.id === "numbers")?.rows, [{ a: 5, b: 1.5, c: 2, d: 0.1, e: 0.1, f: true, g: null, h: "[1.5]", i: 7, j: -0.05, k: null }]);
});

test("a semicolon ends a statement only outside a string and a comment", () => {
  for (const { sql, parts } of SPLITS) assert.deepEqual(wasm.find((q) => q.id === `split/${sql}`)?.statements, parts, sql);
});

test("the engine needs only the extension file this site serves", () => {
  assert.deepEqual(files(cache), files("public/duckdb-extensions"));
});
