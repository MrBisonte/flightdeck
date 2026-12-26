import type { Query, Row } from "./queries.ts";

/** The longest bar of a column: 100 for a share, the largest value of the query for a rate. */
export function barScale(query: Query, column: string, kind: "share" | "rate"): number {
  if (kind === "share") return 100;
  return Math.max(0, ...query.rows.map((row) => Number(row[column] ?? 0)));
}

/** The length of a bar as a CSS width. A value over the scale stops at the end of the track. */
export function barWidth(value: number, scale: number): string {
  const share = scale > 0 ? Math.min(Math.max(value / scale, 0), 1) : 0;
  return `${(share * 100).toFixed(1)}%`;
}

/** Where the pile of each boss starts in the chart of fight lengths, in blocks from the bottom. */
export interface Lanes {
  floors: { boss: string; floor: number }[];
  /** The height of the chart, in blocks. */
  height: number;
}

/** Give each boss a lane as high as its largest pile, with one empty block between lanes. The first boss is at the top. */
export function lanes(rows: Row[]): Lanes {
  const highest = new Map<string, number>();
  for (const { boss, place } of rows) highest.set(String(boss), Math.max(highest.get(String(boss)) ?? 0, Number(place)));
  let height = 0;
  const floors = [...highest].reverse().map(([boss, blocks], i) => {
    const floor = height + (i > 0 ? 1 : 0);
    height = floor + blocks;
    return { boss, floor };
  });
  return { floors, height };
}
