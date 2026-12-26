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
  for (const raw of ["Failed to fetch dynamically imported module: https://x/a.js", "Failed to fetch", "NetworkError when attempting to fetch resource.", "Load failed"]) {
    assert.equal(failure(raw), "The download failed. Check the connection, and run the query again.");
  }
});
