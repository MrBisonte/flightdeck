/** One value of a query row. */
export type Value = string | number | boolean | null;

/** How a number is shown. Both parts are optional. */
export interface NumberFormat {
  /** Digits after the decimal point. Without it, up to two are shown, or the first two that are not zero. */
  digits?: number;
  /** Text after the number, for example "s" or "%". */
  unit?: string;
}

/**
 * One value of an Arrow column, a date or a timestamp as DuckDB prints it. Arrow gives
 * both as milliseconds. type is the name of the Arrow type of the column.
 */
export function plain(value: unknown, type: string): Value {
  if (value === null || value === undefined) return null;
  if (typeof value === "number" && /^(Timestamp|Date)/.test(type)) {
    const moment = new Date(value);
    if (Number.isNaN(moment.getTime())) return "out of range";
    const text = moment.toISOString().replace("T", " ").replace("Z", "");
    return type.startsWith("Date") ? text.slice(0, -13) : text.replace(/\.?0+$/, "");
  }
  if (typeof value === "number" || typeof value === "string" || typeof value === "boolean") return value;
  if (typeof value === "bigint") return Number(value);
  return String(value);
}

/** One value of a query that a reader wrote: no thousands separator, because it can be a year or an id. */
export function raw(value: Value): string {
  if (typeof value !== "number" || Number.isInteger(value)) return typeof value === "number" ? String(value) : show(value);
  // Ten digits hide the noise of a binary fraction, such as 0.30000000000000004.
  return String(Number(value.toPrecision(10)));
}

/** What a reader sees for one value. A missing value reads "n/a". */
export function show(value: Value, { digits, unit }: NumberFormat = {}): string {
  if (value === null) return "n/a";
  if (typeof value === "boolean") return value ? "yes" : "no";
  if (typeof value === "string") return value;
  const small = digits === undefined && value !== 0 && Math.abs(value) < 0.1;
  const text = new Intl.NumberFormat("en-GB", small ? { maximumSignificantDigits: 2 } : {
    minimumFractionDigits: digits ?? 0,
    maximumFractionDigits: digits ?? 2,
  }).format(value);
  if (!unit) return text;
  return unit === "%" ? `${text}%` : `${text} ${unit}`;
}
