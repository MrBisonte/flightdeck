/** What a reader sees when DuckDB in the browser refuses a query. */
export function failure(message: string): string {
  const table = /Table with name (.+?) does not exist/.exec(message)?.[1];
  if (table) return `There is no table with the name "${table}". The page Explore lists every table.`;
  // Chrome, Firefox and Safari each say it in their own words.
  if (/^(Failed to fetch|NetworkError|Load failed|error loading dynamically imported module)/.test(message)) {
    return "The download failed. Check the connection, and run the query again.";
  }
  const missing = /required extension '(\w+)'/.exec(message)?.[1];
  if (!missing) return message;
  const reason = missing === "icu" ? ' The date of today and time zones need "icu".' : "";
  return `The query needs the DuckDB extension "${missing}", which this site does not have.${reason}`;
}
