/** What the page needs to run DuckDB in the browser, without the browser: the tests run it in Node. */
import { clockText, dateText, intervalText, momentText, type Value } from "./format.ts";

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

/** One column of an Arrow batch, as far as this file reads it. */
export interface Column {
  type: { typeId: number; scale?: number; unit?: number; timezone?: string | null; listSize?: number; byteWidth?: number; children?: { name: string }[] | null };
  values: ArrayLike<number | bigint> & ArrayBufferView;
  valueOffsets: Int32Array;
  typeIds: Int8Array;
  children: Column[];
  dictionary?: { get(index: number): unknown };
  getValid(row: number): boolean;
}

/** The numbers Arrow gives to its types. */
const KIND = {
  dictionary: -1, int: 2, float: 3, binary: 4, utf8: 5, bool: 6, decimal: 7, date: 8, time: 9, timestamp: 10,
  interval: 11, list: 12, struct: 13, union: 14, fixedBinary: 15, fixedList: 16, map: 17,
} as const;

/** Units in one second, by the unit number of Arrow. */
const PER_SECOND = [1n, 1_000n, 1_000_000n, 1_000_000_000n];

/** A whole number, or its digits when a JavaScript number cannot hold it. */
function whole(value: number | bigint): Value {
  const number = Number(value);
  return Number.isSafeInteger(number) ? number : String(value);
}

/** The shortest number that a 32 bit float keeps: 0.1, not 0.10000000149011612. */
function single(value: number): number {
  for (let digits = 6; digits < 9; digits++) {
    const short = Number(value.toPrecision(digits));
    if (Math.fround(short) === value) return short;
  }
  return value;
}

function decimal({ type, values }: Column, row: number): Value {
  const words = values.byteLength / values.length === 4 ? 4 : 1;
  let digits = 0n;
  for (let i = words - 1; i >= 0; i--) digits = (digits << 32n) | BigInt(values[row * words + i]!);
  digits = BigInt.asIntN(128, digits);
  const text = String(digits < 0n ? -digits : digits).padStart(type.scale! + 1, "0");
  const point = text.length - type.scale!;
  const exact = `${digits < 0n ? "-" : ""}${text.slice(0, point)}${type.scale ? `.${text.slice(point)}` : ""}`;
  return text.length <= 15 ? Number(exact) : exact;
}

/** Bytes as DuckDB prints them. A bit string looks the same, because Arrow does not mark it. */
const blob = (bytes: Uint8Array): string => Array.from(bytes, (b) =>
  b < 32 || b > 126 || b === 0x22 || b === 0x27 || b === 0x5c ? `\\x${b.toString(16).toUpperCase().padStart(2, "0")}` : String.fromCharCode(b)).join("");

/** Arrow keeps an interval in 16 bytes: months, days, nanoseconds. Its own reader gives the first two only. */
function interval({ values }: Column, row: number): string {
  const view = new DataView(values.buffer, values.byteOffset + row * 16, 16);
  return intervalText(view.getInt32(0, true), view.getInt32(4, true), view.getBigInt64(8, true) / 1000n);
}

/** Text inside a list has quotes where it would be unclear without them, as in DuckDB. */
function part(value: Value): string {
  if (value === null) return "NULL";
  if (typeof value !== "string") return String(value);
  const unclear = value === "" || value.trim() !== value || /^null$/i.test(value) || /[\\'"()[\]{}:=,]/.test(value);
  return unclear ? `'${value.replace(/[\\']/g, "\\$&")}'` : value;
}

const NESTED: number[] = [KIND.list, KIND.fixedList, KIND.struct, KIND.map];
/** Types whose text never needs quotes inside a list. */
const BARE: number[] = [...NESTED, KIND.binary];
/** A value inside a list, a struct or a map. */
const inner = (column: Column, row: number): string => {
  const value = cell(column, row);
  return BARE.includes(column.type.typeId) && value !== null ? String(value) : part(value);
};
const range = (from: number, to: number) => Array.from({ length: to - from }, (_, i) => from + i);

function nested(column: Column, row: number): string {
  const { type, children, valueOffsets } = column;
  const first = children[0]!;
  if (type.typeId === KIND.struct) {
    return `{${children.map((child, i) => `'${type.children![i]!.name}': ${inner(child, row)}`).join(", ")}}`;
  }
  if (type.typeId === KIND.fixedList) {
    return `[${range(row * type.listSize!, (row + 1) * type.listSize!).map((i) => inner(first, i)).join(", ")}]`;
  }
  const rows = range(valueOffsets[row]!, valueOffsets[row + 1]!);
  if (type.typeId === KIND.list) return `[${rows.map((i) => inner(first, i)).join(", ")}]`;
  const [keys, values] = first.children as [Column, Column];
  return `{${rows.map((i) => `${inner(keys, i)}=${inner(values, i)}`).join(", ")}}`;
}

/** The value of a union is in the column of the member it has. */
const member = ({ typeIds, children }: Column, row: number): Value => cell(children[typeIds[row]!]!, row);

/** One value of a result: a number stays a number, and every other type reads as DuckDB prints it. */
export function cell(column: Column, row: number): Value {
  const { type, values, valueOffsets } = column;
  if (type.typeId !== KIND.union && !column.getValid(row)) return null;
  const bytes = (from: number, to: number) => (values as unknown as Uint8Array).subarray(from, to);
  switch (type.typeId) {
    case KIND.int: return whole(values[row]!);
    case KIND.float: return values instanceof Float32Array ? single(values[row]!) : Number(values[row]);
    case KIND.bool: return ((Number(values[row >> 3]) >> (row & 7)) & 1) === 1;
    case KIND.utf8: return new TextDecoder().decode(bytes(valueOffsets[row]!, valueOffsets[row + 1]!));
    case KIND.binary: return blob(bytes(valueOffsets[row]!, valueOffsets[row + 1]!));
    case KIND.fixedBinary: return blob(bytes(row * type.byteWidth!, (row + 1) * type.byteWidth!));
    case KIND.decimal: return decimal(column, row);
    case KIND.date: return dateText(Number(values[row]));
    case KIND.time: return clockText(BigInt(values[row]!), PER_SECOND[type.unit!]!);
    case KIND.timestamp: return momentText(BigInt(values[row]!), PER_SECOND[type.unit!]!) + (type.timezone ? "+00" : "");
    case KIND.interval: return interval(column, row);
    case KIND.dictionary: return String(column.dictionary!.get(Number(values[row])));
    case KIND.union: return member(column, row);
    default: return NESTED.includes(type.typeId) ? nested(column, row) : "this page cannot show this type";
  }
}

/** One batch of a result, as Arrow gives it. */
export interface Batch {
  numRows: number;
  schema: { fields: { name: string }[] };
  data: { children: Column[] };
}

/** The rows of a batch, each in column order, because two columns can have one name. */
export const rowsOf = ({ numRows, data }: Batch): Value[][] =>
  range(0, numRows).map((row) => data.children.map((column) => cell(column, row)));
