/** The logic of the replay on the page Play: scales, steps and the drawing of each fighter. */

/** Steps an axis may use. A reader counts in them without effort. */
export const TIME_STEPS = [5, 10, 20, 30, 60, 120, 300, 600, 1800, 3600] as const;
export const COUNT_STEPS = [1, 2, 5, 10, 20, 50, 100, 200, 500, 1000] as const;

/** Seconds as minutes and seconds. It cuts, so 59.9 is still 0:59. The query cuts too. */
export function clock(seconds: number): string {
  const whole = Math.floor(seconds);
  return `${Math.floor(whole / 60)}:${String(whole % 60).padStart(2, "0")}`;
}

/** The marks of an axis from 0 to `end`, with at most `most` steps. */
export function ticks(end: number, steps: readonly number[], most: number): number[] {
  let step = steps.find((s) => end / s <= most) ?? steps.at(-1)!;
  while (end / step > most) step *= 2;
  return Array.from({ length: Math.floor(end / step) + 1 }, (_, i) => i * step);
}

/** One value that holds from `from` to `to`, in seconds. */
export interface Stretch<T> {
  value: T;
  from: number;
  to: number;
}

/** Join neighbour rows with the same value. The last stretch reaches `end`. */
export function stretches<K extends string, T>(rows: ({ x_s: number } & Record<K, T>)[], key: K, end: number): Stretch<T>[] {
  const found: Stretch<T>[] = [];
  for (const row of rows) {
    const last = found.at(-1);
    if (last?.value === row[key]) continue;
    if (last) last.to = row.x_s;
    found.push({ value: row[key], from: row.x_s, to: end });
  }
  return found;
}

const share = (part: number, whole: number): number => (whole > 0 ? part / whole : 0);
const short = (n: number): string => String(Number(n.toFixed(2)));

/** A line of steps in a box of 1000 by 100. Each value holds until the next point, the last one until `end`. */
export function stepLine(points: { x: number; y: number }[], end: number, top: number): string {
  if (points.length === 0) return "";
  const across = (x: number) => short(1000 * share(x, end));
  const up = (y: number) => short(100 - 100 * share(y, top));
  const [first, ...rest] = points as [{ x: number; y: number }, ...{ x: number; y: number }[]];
  return `M${across(first.x)} ${up(first.y)}${rest.map((p) => `H${across(p.x)}V${up(p.y)}`).join("")}H1000`;
}

/** The last row at or before `x`. Before the first row it is the first row. */
export function stateAt<T extends { x: number }>(track: T[], x: number): T | undefined {
  return track.findLast((row) => row.x <= x) ?? track[0];
}

/** A lane for each mark, so two marks of one lane are `gap` or more apart. The marks come in order. */
export function lanes(places: number[], gap: number): number[] {
  const last: number[] = [];
  return places.map((x) => {
    const free = last.findIndex((before) => x - before >= gap);
    const lane = free === -1 ? last.length : free;
    last[lane] = x;
    return lane;
  });
}

/** `portrait` only says who it is, so any drawing will do. */
export type Pose = "standing" | "beaten" | "portrait";

/** The id of the best drawing for this pose, or null. A lying drawing never stands for one who still fights. */
export function drawing(sheet: ReadonlySet<string>, key: string, pose: Pose): string | null {
  const choices: Record<Pose, string[]> = {
    standing: [key],
    beaten: [`${key}_down`, key],
    portrait: [key, `${key}_down`],
  };
  return choices[pose].find((id) => sheet.has(id)) ?? null;
}

/** Rows of `#` and `.` as one path, one unit per pixel. */
export function pixels(rows: string[]): string {
  return rows.flatMap((row, y) => [...row.matchAll(/#+/g)].map(({ 0: run, index }) =>
    `M${index} ${y}h${run.length}v1h-${run.length}z`)).join("");
}
