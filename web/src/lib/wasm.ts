/**
 * How DuckDB opens in the browser. The build turns these types into numbers
 * too, so a query the reader runs shows the values of the page.
 */
export const ENGINE = { query: { castBigIntToDouble: true, castDecimalToDouble: true } };
