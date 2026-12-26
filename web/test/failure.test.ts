import assert from "node:assert/strict";
import { test } from "node:test";
import { failure } from "../src/lib/failure.ts";

test("a missing extension reads as a limit of this site, without its address", () => {
  const raw = "Extension Autoloading Error: An error occurred while trying to automatically install the required extension 'icu':\nExtension http://x/icu.duckdb_extension.wasm is not available";
  assert.equal(failure(raw), 'The query needs the DuckDB extension "icu", which this site does not have. The date of today and time zones need "icu".');
  assert.equal(failure(raw.replaceAll("icu", "spatial")), 'The query needs the DuckDB extension "spatial", which this site does not have.');
});

test("every other failure keeps the words of DuckDB", () => {
  const raw = "Binder Error: Referenced column \"kill\" not found in FROM clause!\nCandidate bindings: \"kills\"";
  assert.equal(failure(raw), raw);
});

test("a wrong table name points to the list, because DuckDB knows only the tables a query has named", () => {
  assert.equal(failure('Catalog Error: Table with name fact_runs does not exist!\nDid you mean "duckdb_types or pg_attribute"?'),
    'There is no table with the name "fact_runs". The page Explore lists every table.');
});

test("a lost connection says what to do", () => {
  for (const raw of ["Failed to fetch dynamically imported module: https://x/a.js", "Failed to fetch", "network error", "Error in input stream", "The network connection was lost.", "NetworkError when attempting to fetch resource.", "Load failed"]) {
    assert.equal(failure(raw), "The download failed. Check the connection, and run the query again.");
  }
});

test("a JSON error reads as the text form does", () => {
  const raw = JSON.stringify({ exception_type: "Parser", exception_message: 'syntax error at or near "SELEC"\n\nLINE 1: SELEC 1', position: "0" });
  assert.equal(failure(raw), 'Parser Error: syntax error at or near "SELEC"\n\nLINE 1: SELEC 1');
  assert.equal(failure('{"exception_type" is not JSON'), '{"exception_type" is not JSON');
});

test("an extension file that does not load has no address in the message", () => {
  const raw = (name: string) => `IO Error: Extension https://x/duckdb-extensions/v1.4.3/wasm_eh/${name}.duckdb_extension.wasm is not available`;
  assert.equal(failure(raw("parquet")), "The download failed. Check the connection, and run the query again.");
  assert.equal(failure(raw("httpfs")), 'The query needs the DuckDB extension "httpfs", which this site does not have.');
});

test("a full memory gives advice that works in a browser", () => {
  assert.equal(failure("Out of Memory Error: failed to allocate data of size 16.0 MiB\nOr set SET temp_directory='/path/to/tmp.tmp'"),
    "The query needs more memory than this browser gives DuckDB. Read fewer rows or columns.");
});
