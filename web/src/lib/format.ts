/** One value of a query row. */
export type Value = string | number | boolean | null;

/** How a number is shown. Both parts are optional. */
export interface NumberFormat {
  /** Digits after the decimal point. Without it, up to two are shown. */
  digits?: number;
  /** Text after the number, for example "s" or "%". */
  unit?: string;
}

/** What a reader sees for one value. A missing value reads "n/a". */
export function show(value: Value, { digits, unit }: NumberFormat = {}): string {
  if (value === null) return "n/a";
  if (typeof value === "boolean") return value ? "yes" : "no";
  if (typeof value === "string") return value;
  const text = new Intl.NumberFormat("en-GB", {
    minimumFractionDigits: digits ?? 0,
    maximumFractionDigits: digits ?? 2,
  }).format(value);
  if (!unit) return text;
  return unit === "%" ? `${text}%` : `${text} ${unit}`;
}
