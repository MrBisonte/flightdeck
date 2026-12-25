/**
 * Runs queries in DuckDB-WASM, the engine of the reader's browser. Its own
 * process, because the engine keeps extensions in the home folder and the
 * parent gives it an empty one. In: JSON on stdin. Out: JSON on stdout.
 */
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { text } from "node:stream/consumers";
import { ENGINE } from "../src/lib/wasm.ts";

export interface Job {
  curated: string;
  relations: string[];
  queries: { id: string; sql: string }[];
}

const { curated, relations, queries } = JSON.parse(await text(process.stdin)) as Job;
const file = createRequire(import.meta.url).resolve("@duckdb/duckdb-wasm/dist/duckdb-node-blocking.cjs");
const duckdb = createRequire(import.meta.url)(file);
const bundle = (name: string) => ({ mainModule: join(dirname(file), `duckdb-${name}.wasm`) });

const db = await duckdb.createDuckDB({ mvp: bundle("mvp"), eh: bundle("eh") }, new duckdb.VoidLogger(), duckdb.NODE_RUNTIME);
await db.instantiate(() => {});
db.open(ENGINE);
const connection = db.connect();
for (const name of relations) {
  db.registerFileBuffer(`${name}.parquet`, new Uint8Array(readFileSync(join(curated, `${name}.parquet`))));
  connection.query(`CREATE VIEW "${name}" AS FROM read_parquet('${name}.parquet')`);
}
const results = queries.map(({ id, sql }) => {
  try {
    return { id, rows: connection.query(sql).toArray().map((r: { toJSON(): unknown }) => r.toJSON()) };
  } catch (error) {
    return { id, error: String(error) };
  }
});
process.stdout.write(JSON.stringify(results, (_, v) => (typeof v === "bigint" ? Number(v) : v)));
process.exit(0);
