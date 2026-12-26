import { AsyncDuckDB, VoidLogger, type AsyncDuckDBConnection } from "@duckdb/duckdb-wasm";
import workerFile from "@duckdb/duckdb-wasm/dist/duckdb-browser-eh.worker.js?url";
import wasmFile from "@duckdb/duckdb-wasm/dist/duckdb-eh.wasm?url";
import type { Size } from "../lib/explore.ts";
import type { Value } from "../lib/format.ts";
import { url } from "../lib/site.ts";
import { download, publishView, rowsOf, statements, turns, type Batch } from "../lib/wasm.ts";

/** What a query gave: the column names, and the rows in column order. */
export interface Result extends Omit<Size, "rows"> {
  columns: string[];
  rows: Value[][];
}

/** The page takes no more rows than this. A join without a condition can have millions, and they stop the page. */
const MAX_ROWS = 100_000;
/** A download ends when nothing arrives for this long. A slow line has no other limit. */
const IDLE_MS = 30_000;
/** The start of the engine, without any download. A slow phone needs some seconds. */
const START_MS = 60_000;

interface Engine {
  db: AsyncDuckDB;
  connection: AsyncDuckDBConnection;
  /** The published relations, and those whose file this engine has. */
  published: string[];
  loaded: Set<string>;
}

/** One life of the engine, from its start to a stop or a fault. */
interface Session {
  engine: Promise<Engine>;
  /** Its signal ends the session. The reason is what the reader sees. */
  ended: AbortController;
}
let session: Session | undefined;
/** One connection does one query at a time, so the boxes of a page take turns. */
const inTurn = turns();

const absolute = (path: string): string => new URL(path, location.href).href;
const data = (path: string, signal: AbortSignal) => download(absolute(url(`data/${path}`)), IDLE_MS, signal);

/** The two files of the engine, as addresses in this browser, so a restart downloads nothing. */
const kept = new Map<string, string>();
async function keep(file: string, type: string, signal: AbortSignal): Promise<string> {
  if (!kept.has(file)) kept.set(file, URL.createObjectURL(new Blob([await download(absolute(file), IDLE_MS, signal)], { type })));
  return kept.get(file)!;
}

async function open(db: AsyncDuckDB, wasm: string): Promise<AsyncDuckDBConnection> {
  await db.instantiate(wasm);
  await db.open({});
  return db.connect();
}

/** Give DuckDB its Parquet reader from this site. Without this, it asks extensions.duckdb.org. */
async function loadParquet(db: AsyncDuckDB, connection: AsyncDuckDBConnection, signal: AbortSignal): Promise<void> {
  const from = absolute(url("duckdb-extensions"));
  // LOAD has no limit of its own. So the page downloads the file first, and LOAD takes it from the cache.
  await download(`${from}/${await db.getVersion()}/wasm_eh/parquet.duckdb_extension.wasm`, IDLE_MS, signal);
  await connection.query(`SET custom_extension_repository = '${from}'`);
  await connection.query("LOAD parquet");
}

async function start(ended: AbortController): Promise<Engine> {
  const { signal } = ended;
  const [list, script, wasm] = await Promise.all([
    data("index.json", signal), keep(workerFile, "text/javascript", signal), keep(wasmFile, "application/wasm", signal),
  ]);
  const worker = new Worker(script);
  // DuckDB answers no open request after a fault in its worker, so the session must end here.
  worker.addEventListener("error", () => ended.abort(new Error("DuckDB stopped with a fault. Run the query again.")));
  signal.addEventListener("abort", () => worker.terminate());
  const db = new AsyncDuckDB(new VoidLogger(), worker);
  const late = setTimeout(() => ended.abort(new Error("DuckDB did not start in this browser. Run the query again, or use another browser.")), START_MS);
  const connection = await open(db, wasm).finally(() => clearTimeout(late));
  await loadParquet(db, connection, signal);
  return { db, connection, published: JSON.parse(new TextDecoder().decode(list)) as string[], loaded: new Set() };
}

function begin(): Session {
  const ended = new AbortController();
  const engine = start(ended);
  const mine: Session = { engine, ended };
  ended.signal.addEventListener("abort", () => { if (session === mine) session = undefined; });
  // A failed start must not stop a second try.
  engine.catch((error) => ended.abort(error));
  return mine;
}

/** SQL about the catalog itself, which needs every relation. */
const CATALOG = /\b(duckdb_\w+|information_schema|show)\b/i;

/**
 * Make a view for each published relation that the SQL names. The view is made again on
 * each run, because the SQL of an earlier run can have dropped or replaced it.
 */
async function load({ db, connection, published, loaded }: Engine, sql: string, signal: AbortSignal): Promise<void> {
  const words = new Set(sql.toLowerCase().match(/\w+/g));
  const wanted = published.filter((name) => words.has(name) || CATALOG.test(sql));
  for (const name of wanted) {
    const file = `${name}.parquet`;
    if (!loaded.has(name)) {
      await db.registerFileBuffer(file, await data(file, signal));
      loaded.add(name);
    }
    await publishView((statement) => connection.query(statement), name);
  }
}

/** Run one statement and take its rows in batches, so the page answers between them. */
async function take(connection: AsyncDuckDBConnection, sql: string): Promise<Omit<Result, "statements">> {
  const reader = await connection.send(sql, true);
  await reader.open();
  const columns = reader.schema.fields.map((field) => String(field.name));
  const rows: Value[][] = [];
  for await (const batch of reader) {
    for (const row of rowsOf(batch as unknown as Batch)) {
      if (rows.length === MAX_ROWS) return { columns, rows, more: true };
      rows.push(row);
    }
  }
  return { columns, rows, more: false };
}

async function answer(mine: Session, sql: string): Promise<Result> {
  const engine = await mine.engine;
  await load(engine, sql, mine.ended.signal);
  const parts = statements(sql, await engine.db.tokenize(sql));
  let result: Omit<Result, "statements"> = { columns: [], rows: [], more: false };
  for (const part of parts) result = await take(engine.connection, part);
  return { ...result, statements: parts.length };
}

/** One run, from its turn to its end. A stop ends the engine too, because nothing else ends a query. */
async function runNow(sql: string, stop: AbortSignal): Promise<Result> {
  const mine = (session ??= begin());
  const { signal } = mine.ended;
  const end = () => mine.ended.abort(new DOMException("You stopped the query. The next run starts DuckDB again, without the tables that your SQL made.", "AbortError"));
  stop.addEventListener("abort", end);
  const over = new Promise<never>((_, reject) => signal.addEventListener("abort", () => reject(signal.reason)));
  try {
    return await Promise.race([answer(mine, sql), over]);
  } finally {
    stop.removeEventListener("abort", end);
  }
}

/** Run SQL over the published relations, in this browser. Any relation can be named. */
export const runSql = (sql: string, stop: AbortSignal): Promise<Result> => inTurn(() => runNow(sql, stop), stop);
