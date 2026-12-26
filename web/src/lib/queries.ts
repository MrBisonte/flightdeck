import { execFile } from "node:child_process";
import { readFile, readdir } from "node:fs/promises";
import { join, resolve } from "node:path";
import { show, type NumberFormat, type Value } from "./format.ts";

/** One result row, by column name. */
export type Row = Record<string, Value>;

/** One column of a table: the column of the query, its heading and how a number reads. */
export interface Column extends NumberFormat {
  key: string;
  label: string;
  /** The column with a small text under the value. */
  note?: string;
}

/** One named query of a page, with its SQL and its result. */
export interface Query {
  /** `<file>/<name>`, for example `sample/runs`. */
  id: string;
  sql: string;
  columns: { name: string; numeric: boolean }[];
  rows: Row[];
}

/** Where the SQL files and the published Parquet files are. */
export interface Places {
  queries: string;
  curated: string;
}

/** Run DuckDB with these arguments and return what it prints. */
export type RunDuckdb = (args: string[]) => Promise<string>;

/** Why a query stopped the build. */
export type FailureKind = "no-file" | "no-cli" | "no-parquet" | "bad-sql";

/** A query failure that names the query, the cause and the fix. */
export class QueryError extends Error {
  readonly kind: FailureKind;
  constructor(kind: FailureKind, what: string, fix: string) {
    super(`${what}\nFix: ${fix}`);
    this.name = "QueryError";
    this.kind = kind;
  }
}

/** The folders of this repository. Every npm script runs in web/. */
export const PLACES: Places = {
  queries: resolve("src/queries"),
  curated: resolve("../warehouse/curated"),
};

/** Run the DuckDB command line from PATH. */
export const duckdbCli: RunDuckdb = (args) =>
  new Promise((done, fail) => {
    execFile("duckdb", args, { maxBuffer: 1 << 28 }, (error, stdout, stderr) => {
      if (!error) return done(stdout);
      if (error.code === "ENOENT") return fail(error);
      fail(new Error(stderr.trim() || error.message));
    });
  });

/** Split a query file into its named queries. `-- name: runs` starts one. */
export function parseQueries(file: string, text: string): Map<string, string> {
  const [before = "", ...blocks] = text.split(/^-- name:[ \t]*/m);
  if (/^(?!--)\S/m.test(before)) {
    throw new QueryError("bad-sql", `${file}.sql has SQL before the first name.`, 'Start each query with a line such as "-- name: runs".');
  }
  const found = new Map<string, string>();
  for (const block of blocks) {
    const [name = "", ...lines] = block.split("\n");
    const key = name.trim();
    if (!/^[a-z][a-z0-9_]*$/.test(key) || found.has(key)) {
      throw new QueryError("bad-sql", `${file}.sql has the query name "${key}".`, "Use a name once per file, in lower case letters, digits and underscores.");
    }
    found.set(key, lines.join("\n").trim().replace(/;\s*$/, ""));
  }
  return found;
}

/** The names of the published relations, one per Parquet file. */
export async function relations(curated: string): Promise<string[]> {
  const files = await readdir(curated).catch(() => []);
  return files.filter((f) => f.endsWith(".parquet")).map((f) => f.slice(0, -".parquet".length)).sort();
}

const SPLIT = "@@flightdeck@@";
const NUMERIC = /^(U?(TINY|SMALL|BIG|HUGE)INT|U?INTEGER|FLOAT|DOUBLE|DECIMAL\(.*\))$/;

function views(curated: string, names: string[]): string {
  const folder = curated.replaceAll("\\", "/").replaceAll("'", "''");
  return names.map((n) => `CREATE VIEW "${n}" AS FROM read_parquet('${folder}/${n}.parquet');`).join("\n");
}

/** Explain a DuckDB failure for the query `id`. */
function explain(id: string, error: Error): QueryError {
  const what = `Query "${id}" failed.`;
  if ("code" in error && error.code === "ENOENT") {
    return new QueryError("no-cli", `${what} The duckdb command is not on PATH.`, "Install the DuckDB version that .github/workflows/ci.yml pins.");
  }
  const table = /Table with name (\S+) does not exist/.exec(error.message)?.[1];
  if (table) {
    return new QueryError("no-parquet", `${what} It reads ${table}, and warehouse/curated has no ${table}.parquet.`,
      `Run ./demo.sh build. If the file is still missing, publish ${table} in pipeline/25_publish.sql or correct the name.`);
  }
  return new QueryError("bad-sql", `${what} DuckDB says:\n${error.message}`, `Correct the query in web/src/queries/${id.split("/")[0]}.sql.`);
}

function toRow(row: Row, columns: Query["columns"]): Row {
  // DuckDB writes DECIMAL and HUGEINT as JSON strings.
  return Object.fromEntries(columns.map(({ name, numeric }) => {
    const value = row[name] ?? null;
    return [name, numeric && value !== null ? Number(value) : value];
  }));
}

/** Run one query over the published Parquet files. */
export async function runQuery(id: string, sql: string, curated: string, run: RunDuckdb): Promise<Query> {
  const names = await relations(curated);
  if (names.length === 0) {
    throw new QueryError("no-parquet", `Query "${id}" has no data: ${curated} has no Parquet file.`, "Run ./demo.sh build in the repository root.");
  }
  const args = ["-no-init", "-no-agent", "-bail", "-json",
    "-c", views(curated, names), "-c", `DESCRIBE ${sql}`, "-c", `.print ${SPLIT}`, "-c", sql];
  const out = await run(args).catch((error: Error) => { throw explain(id, error); });
  const [described = "[]", result = "[]"] = out.split(SPLIT);
  const columns = (JSON.parse(described) as { column_name: string; column_type: string }[])
    .map((c) => ({ name: c.column_name, numeric: NUMERIC.test(c.column_type) }));
  return { id, sql, columns, rows: (JSON.parse(result) as Row[]).map((row) => toRow(row, columns)) };
}

/** Run every query of one file. The result has one entry per name. */
export async function loadQueries(file: string, places: Places = PLACES, run: RunDuckdb = duckdbCli): Promise<Record<string, Query>> {
  const path = join(places.queries, `${file}.sql`);
  const text = await readFile(path, "utf8").catch(() => {
    throw new QueryError("no-file", `The query file ${path} does not exist.`, `Create web/src/queries/${file}.sql or correct the name.`);
  });
  const named = [...parseQueries(file, text)];
  const queries = await Promise.all(named.map(([name, sql]) => runQuery(`${file}/${name}`, sql, places.curated, run)));
  const byName = Object.fromEntries(named.map(([name], i) => [name, queries[i]!]));
  // A page that asks for a name the file does not have must stop the build.
  return new Proxy(byName, {
    get(target, name) {
      if (typeof name === "symbol" || name in target || name === "then") return Reflect.get(target, name);
      throw new QueryError("no-file", `${file}.sql has no query "${name}".`, `Add "-- name: ${name}", or use one of: ${Object.keys(target).join(", ")}.`);
    },
  });
}

/** One value of a query, or a failure that names the column. */
export function cell(query: Query, column: string, row = 0): Value {
  const value = query.rows[row]?.[column];
  if (value !== undefined) return value;
  throw new QueryError("bad-sql", `Query "${query.id}" has no column "${column}" in row ${row}. It has ${query.rows.length} rows.`,
    `Use one of: ${query.columns.map((c) => c.name).join(", ")}.`);
}

/** The text a reader sees for one value of a query. */
export const text = (query: Query, column: string, format?: NumberFormat, row = 0): string => show(cell(query, column, row), format);
