/** One value of a query row. */
export type Value = string | number | boolean | null;

/** How a number is shown. Both parts are optional. */
export interface NumberFormat {
  /** Digits after the decimal point. Without it, up to two are shown, or the first two that are not zero. */
  digits?: number;
  /** Text after the number, for example "s" or "%". */
  unit?: string;
}

const two = (n: number | bigint): string => String(n).padStart(2, "0");

/** A date as DuckDB prints it, from the days since 1970. */
export function dateText(days: number): string {
  if (Math.abs(days) === 2 ** 31 - 1) return days > 0 ? "infinity" : "-infinity";
  const moment = new Date(days * 864e5);
  // DuckDB has dates that JavaScript does not have.
  if (Number.isNaN(moment.getTime())) return "out of range";
  const year = moment.getUTCFullYear();
  const text = `${String(year > 0 ? year : 1 - year).padStart(4, "0")}-${two(moment.getUTCMonth() + 1)}-${two(moment.getUTCDate())}`;
  return year > 0 ? text : `${text} (BC)`;
}

/** A time as DuckDB prints it. An interval can have more than 24 hours. `perSecond` is a power of ten. */
export function clockText(units: bigint, perSecond: bigint): string {
  const seconds = units / perSecond;
  const fraction = String(perSecond + (units % perSecond)).slice(1).replace(/0+$/, "");
  return `${two(seconds / 3600n)}:${two((seconds / 60n) % 60n)}:${two(seconds % 60n)}${fraction && `.${fraction}`}`;
}

/** A timestamp as DuckDB prints it, from the units since 1970. */
export function momentText(units: bigint, perSecond: bigint): string {
  if (units === 2n ** 63n - 1n) return "infinity";
  if (units === 1n - 2n ** 63n) return "-infinity";
  const day = 86_400n * perSecond;
  const within = ((units % day) + day) % day;
  const date = dateText(Number((units - within) / day));
  return date === "out of range" ? date : `${date} ${clockText(within, perSecond)}`;
}

/** An interval as DuckDB prints it, for example "1 year 2 months 3 days 01:02:03.5". */
export function intervalText(months: number, days: number, microseconds: bigint): string {
  const named = ([count, name]: [number, string]) => (count === 0 ? [] : [`${count} ${name}${Math.abs(count) === 1 ? "" : "s"}`]);
  const parts = ([[Math.trunc(months / 12), "year"], [months % 12, "month"], [days, "day"]] as [number, string][]).flatMap(named);
  const clock = clockText(microseconds < 0n ? -microseconds : microseconds, 1_000_000n);
  if (microseconds !== 0n || parts.length === 0) parts.push(microseconds < 0n ? `-${clock}` : clock);
  return parts.join(" ");
}

/** One value of a query that a reader wrote: no thousands separator, because it can be a year or an id. */
export function raw(value: Value): string {
  if (typeof value !== "number") return show(value);
  // Ten digits hide the noise of a binary fraction, such as 0.30000000000000004.
  return String(Number.isInteger(value) ? value : Number(value.toPrecision(10)));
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
