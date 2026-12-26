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
const files = (dir: string) => readdirSync(dir, { recursive: true, withFileTypes: true }).filter((f) => f.isFile()).map((f) => f.name);

let cli: Query[] = [];
let wasm: { id: string; rows?: Row[]; error?: string }[] = [];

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
  for (const id of ["reader/after_table", "reader/after_schema", "reader/after_view"]) assert.deepEqual(wasm.find((q) => q.id === id), { id, rows: [{ n: runs }] });
});

test("the engine needs only the extension file this site serves", () => {
  assert.deepEqual(files(cache), files("public/duckdb-extensions"));
});
