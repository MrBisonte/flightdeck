import type { Value } from "./format.ts";

/**
 * The part of an address that carries SQL. A browser does not send it to a server.
 * This coding leaves only characters that a chat program keeps inside a link.
 */
export const fragment = (sql: string): string => `#${new URLSearchParams({ sql })}`;

/** The SQL in the fragment of an address. It is text from a stranger: show it, never run it. */
export function sqlIn(hash: string): string | undefined {
  const sql = new URLSearchParams(hash.replace(/^#/, "")).get("sql");
  return sql?.trim() ? sql : undefined;
}

function field(value: Value): string {
  if (value === null) return "";
  const text = String(value);
  // An empty text gets quotes, so it differs from a missing value.
  return text === "" || /[",\r\n]/.test(text) ? `"${text.replaceAll('"', '""')}"` : text;
}

/** A query result as CSV (RFC 4180). A missing value is an empty field. */
export const csv = (columns: string[], rows: Value[][]): string =>
  [columns, ...rows].map((row) => `${row.map(field).join(",")}\r\n`).join("");

/** Whether the text has every word of the filter. */
export function matches(filter: string, text: string): boolean {
  const within = text.toLowerCase();
  return filter.toLowerCase().split(/\s+/).every((word) => within.includes(word));
}
