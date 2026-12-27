/**
 * Runs queries in DuckDB-WASM, the engine of the reader's browser. Its own
 * process, because the engine keeps extensions in the home folder and the
 * parent gives it an empty one. In: JSON on stdin. Out: JSON on stdout.
 */
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { text } from "node:stream/consumers";
import { rowsOf, publishView, statements, type Batch } from "../src/lib/wasm.ts";

export interface Job {
  curated: string;
  relations: string[];
  /** `remake` is a relation to publish again before the query, as the page does. */
  queries: { id: string; sql: string; remake?: string }[];
}

const { curated, relations, queries } = JSON.parse(await text(process.stdin)) as Job;
const file = createRequire(import.meta.url).resolve("@duckdb/duckdb-wasm/dist/duckdb-node-blocking.cjs");
const duckdb = createRequire(import.meta.url)(file);
const bundle = (name: string) => ({ mainModule: join(dirname(file), `duckdb-${name}.wasm`) });

const db = await duckdb.createDuckDB({ mvp: bundle("mvp"), eh: bundle("eh") }, new duckdb.VoidLogger(), duckdb.NODE_RUNTIME);
await db.instantiate(() => {});
db.open({});
const connection = db.connect();
for (const name of relations) {
  db.registerFileBuffer(`${name}.parquet`, new Uint8Array(readFileSync(join(curated, `${name}.parquet`))));
  await publishView((sql) => connection.query(sql), name);
}
/** The rows as the page reads them, with the column names. */
function rows(sql: string) {
  const { schema, batches } = connection.query(sql) as { schema: Batch["schema"]; batches: Batch[] };
  const names = schema.fields.map((f) => f.name);
  return batches.flatMap(rowsOf).map((row) => Object.fromEntries(row.map((value, i) => [names[i], value])));
}
const results = [];
for (const { id, sql, remake } of queries) {
  try {
    if (remake) await publishView((s) => connection.query(s), remake);
    results.push({ id, rows: rows(sql), statements: statements(sql, db.tokenize(sql)) });
  } catch (error) {
    results.push({ id, error: String(error) });
  }
}
// Exit in the callback: stdout is a pipe, and an earlier exit drops what the parent has not read.
process.stdout.write(JSON.stringify(results), () => process.exit(0));
