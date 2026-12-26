/**
 * How DuckDB opens in the browser. The build turns these types into numbers
 * too, so a query the reader runs shows the values of the page.
 */
export const ENGINE = { query: { castBigIntToDouble: true, castDecimalToDouble: true } };

/** Runs SQL and gives the result, at once or later. */
type Ask = (sql: string) => { numRows: number } | Promise<{ numRows: number }>;

/**
 * Make the view of one published relation, whose file the engine already has. A reader's
 * SQL can have put a table in its place, and a view does not replace a table.
 */
export async function publishView(query: Ask, name: string): Promise<void> {
  const { numRows } = await query(`SELECT 1 FROM duckdb_tables() WHERE lower(table_name) = '${name}' AND schema_name = 'main' AND NOT temporary`);
  if (numRows > 0) await query(`DROP TABLE "${name}"`);
  await query(`CREATE OR REPLACE VIEW "${name}" AS FROM read_parquet('${name}.parquet')`);
}
