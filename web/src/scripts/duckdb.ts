import { AsyncDuckDB, VoidLogger, type AsyncDuckDBConnection } from "@duckdb/duckdb-wasm";
import workerFile from "@duckdb/duckdb-wasm/dist/duckdb-browser-eh.worker.js?url";
import wasmFile from "@duckdb/duckdb-wasm/dist/duckdb-eh.wasm?url";
import type { Value } from "../lib/format.ts";
import { url } from "../lib/site.ts";
import { ENGINE } from "../lib/wasm.ts";

/** What a query gave: the column names, and the rows in column order. */
export interface Result {
  columns: string[];
  rows: Value[][];
}

interface Engine {
  db: AsyncDuckDB;
  connection: AsyncDuckDBConnection;
  /** The published relations, and those this page has loaded. */
  published: string[];
  loaded: Set<string>;
}

const absolute = (path: string): string => new URL(path, location.href).href;

async function download(path: string): Promise<Response> {
  const response = await fetch(url(path));
  if (!response.ok) throw new Error(`${path} did not load (HTTP ${response.status}). Reload the page and run the query again.`);
  return response;
}

async function start(): Promise<Engine> {
  const published = (await (await download("data/index.json")).json()) as string[];
  const db = new AsyncDuckDB(new VoidLogger(), new Worker(absolute(workerFile)));
  await db.instantiate(absolute(wasmFile));
  await db.open(ENGINE);
  const connection = await db.connect();
  // Without this, DuckDB asks extensions.duckdb.org for its Parquet reader.
  await connection.query(`SET custom_extension_repository = '${absolute(url("duckdb-extensions"))}'`);
  await connection.query("LOAD parquet");
  return { db, connection, published, loaded: new Set() };
}

let engine: Promise<Engine> | undefined;

/** SQL about the catalog itself, which needs every relation. */
const CATALOG = /\b(duckdb_\w+|information_schema|show)\b/i;

/** Make a view for each published relation that the SQL names. */
async function load({ db, connection, published, loaded }: Engine, sql: string): Promise<void> {
  const words = new Set(sql.toLowerCase().match(/\w+/g));
  const wanted = published.filter((name) => words.has(name) || CATALOG.test(sql));
  for (const name of wanted.filter((n) => !loaded.has(n))) {
    const file = `${name}.parquet`;
    await db.registerFileBuffer(file, new Uint8Array(await (await download(`data/${file}`)).arrayBuffer()));
    await connection.query(`CREATE OR REPLACE VIEW "${name}" AS FROM read_parquet('${file}')`);
    loaded.add(name);
  }
}

/** Run SQL over the published relations, in this browser. Any relation can be named. */
export async function runSql(sql: string): Promise<Result> {
  engine ??= start();
  // A failed start must not stop a second try.
  engine.catch(() => { engine = undefined; });
  const ready = await engine;
  await load(ready, sql);
  const result = await ready.connection.query(sql);
  // By position, because two columns of a query can have one name.
  const vectors = result.schema.fields.map((_, i) => result.getChildAt(i));
  return {
    columns: result.schema.fields.map((field) => String(field.name)),
    rows: Array.from({ length: result.numRows }, (_, r) => vectors.map((v) => plain(v?.get(r)))),
  };
}

function plain(value: unknown): Value {
  if (value === null || value === undefined) return null;
  if (typeof value === "number" || typeof value === "string" || typeof value === "boolean") return value;
  if (typeof value === "bigint") return Number(value);
  return String(value);
}
