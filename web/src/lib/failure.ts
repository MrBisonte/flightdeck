/** What a reader sees when DuckDB in the browser refuses a query. */
export function failure(message: string): string {
  const missing = /required extension '(\w+)'/.exec(message)?.[1];
  if (!missing) return message;
  const reason = missing === "icu" ? ' The date of today and time zones need "icu".' : "";
  return `The query needs the DuckDB extension "${missing}", which this site does not have.${reason}`;
}
