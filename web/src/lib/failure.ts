const LOST = "The download failed. Check the connection, and run the query again.";

/** DuckDB gives some errors as JSON, for example {"exception_type":"Parser","exception_message":"..."}. */
function words(message: string): string {
  if (!message.startsWith('{"exception_type"')) return message;
  try {
    const { exception_type, exception_message } = JSON.parse(message) as Record<string, string>;
    return `${exception_type} Error: ${exception_message}`;
  } catch {
    return message;
  }
}

/** What a reader sees when DuckDB in the browser refuses a query. */
export function failure(answer: string): string {
  const message = words(answer);
  const table = /Table with name (.+?) does not exist/.exec(message)?.[1];
  if (table) return `There is no table with the name "${table}". The page Explore lists every table.`;
  if (message.startsWith("Out of Memory Error")) return "The query needs more memory than this browser gives DuckDB. Read fewer rows or columns.";
  // Chrome, Firefox and Safari each say it in their own words, before the first byte and after it.
  if (/^(Failed to fetch|NetworkError|Load failed|error loading dynamically imported module|network error|Error in input stream|The network connection was lost)/i.test(message)) {
    return LOST;
  }
  const missing = (/required extension '(\w+)'/.exec(message) ?? /Extension \S*?(\w+)\.duckdb_extension\S* is not available/.exec(message))?.[1];
  // The site has this one, so only a lost connection can hide it.
  if (missing === "parquet") return LOST;
  if (!missing) return message;
  const reason = missing === "icu" ? ' The date of today and time zones need "icu".' : "";
  return `The query needs the DuckDB extension "${missing}", which this site does not have.${reason}`;
}
