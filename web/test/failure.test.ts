import assert from "node:assert/strict";
import { test } from "node:test";
import { failure } from "../src/lib/failure.ts";

test("a missing extension reads as a limit of this site, without its address", () => {
  const raw = "Extension Autoloading Error: An error occurred while trying to automatically install the required extension 'icu':\nExtension http://x/icu.duckdb_extension.wasm is not available";
  assert.equal(failure(raw), 'The query needs the DuckDB extension "icu", which this site does not have. The date of today and time zones need "icu".');
  assert.equal(failure(raw.replaceAll("icu", "spatial")), 'The query needs the DuckDB extension "spatial", which this site does not have.');
});

test("every other failure keeps the words of DuckDB", () => {
  const raw = "Catalog Error: Table with name fact_fight does not exist!\nDid you mean \"fact_run\"?";
  assert.equal(failure(raw), raw);
});
