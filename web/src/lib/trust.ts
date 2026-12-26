import * as Plot from "@observablehq/plot";
import type { Draw } from "./chart.ts";
import type { Query } from "./queries.ts";

/** The address of a file in the source of this repository. */
export const source = (path: string): string => `https://github.com/MrBisonte/flightdeck/blob/main/${path}`;

const BONE = "var(--bone)";
const CLOCK_COLORS = { domain: ["Server clock", "Game clock"], range: ["var(--crow)", "var(--ice)"] };

/** One bar per clock. The empty part of a bar is time in which that clock stands still. */
export const drawClocks = (lanes: Query): Draw => (size) => {
  const end = Math.max(...lanes.rows.map((r) => Number(r.to_minute)));
  return {
    height: 170,
    marginLeft: size === "wide" ? 120 : 62,
    marginBottom: 46,
    x: { label: "Minutes since the run started", domain: [0, end], ticks: size === "wide" ? 8 : 4 },
    y: {
      label: null, tickSize: 0, domain: CLOCK_COLORS.domain,
      tickFormat: (clock: string) => (size === "wide" ? clock : clock.replace(" clock", "")),
    },
    color: CLOCK_COLORS,
    marks: [
      Plot.barX(CLOCK_COLORS.domain, { x1: 0, x2: end, y: (d) => d, fill: "var(--line)", fillOpacity: 0.55, insetTop: 8, insetBottom: 8 }),
      // The stroke keeps a stretch of a few seconds visible in a run of many hours.
      Plot.barX(lanes.rows, { x1: "from_minute", x2: "to_minute", y: "clock", fill: "clock", stroke: "clock", strokeWidth: 1.5, insetTop: 8, insetBottom: 8 }),
    ],
  };
};

/** The length columns of the query `silences`, shortest first. */
const LENGTHS = [
  { column: "under_half_a_minute", wide: "under 30 s", narrow: "<30 s" },
  { column: "about_a_minute", wide: "30 to 70 s", narrow: "30-70 s" },
  { column: "up_to_ten_minutes", wide: "up to 10 min", narrow: "<10 min" },
  { column: "up_to_an_hour", wide: "up to 1 hour", narrow: "<1 h" },
  { column: "over_an_hour", wide: "over 1 hour", narrow: ">1 h" },
] as const;

/** A grid of causes and lengths. The area of a circle is the number of silences. */
export const drawSilences = (silences: Query, unexplained: string): Draw => (size) => {
  const cells = silences.rows.flatMap((row) => LENGTHS.map((l) => ({ cause: row.cause, length: l[size], count: Number(row[l.column]) })));
  const causes = silences.rows.map((r) => String(r.cause));
  const wide = size === "wide";
  const most = Math.max(1, ...cells.map((c) => c.count));
  const largest = wide ? 28 : 18;
  /** Where the number of a circle goes: to the right on the wide drawing, under it on the narrow one. */
  const beside = (count: number) => largest * Math.sqrt(count / most) + (wide ? 8 : 12);
  const shown = cells.filter((c) => c.count > 0);
  const empty = silences.rows.filter((r) => r.silences === 0).map((r) => String(r.cause));
  return {
    height: wide ? 320 : 470,
    marginLeft: wide ? 300 : 8,
    marginRight: 8,
    marginTop: 34,
    marginBottom: 8,
    x: { axis: "top", label: null, tickSize: 0, domain: LENGTHS.map((l) => l[size]) },
    y: { axis: wide ? "left" : null, label: null, tickSize: 0, domain: causes },
    r: { type: "sqrt", domain: [0, most], range: [0, largest] },
    marks: [
      Plot.ruleY(causes, { y: (d) => d, stroke: "var(--rule)", dy: wide ? 0 : 6 }),
      Plot.dot(shown, {
        x: "length", y: "cause", r: "count", dy: wide ? 0 : 6,
        fill: (c) => (c.cause === unexplained ? "var(--gold)" : "var(--crow)"),
      }),
      ...shown.map((cell) => Plot.text([cell], {
        x: "length", y: "cause", text: (c) => String(c.count), fill: BONE, fontWeight: 700,
        textAnchor: wide ? "start" : "middle", dx: wide ? beside(cell.count) : 0, dy: wide ? 0 : 6 + beside(cell.count),
        stroke: "var(--title)", strokeWidth: 5,
      })),
      Plot.text(empty, { y: (d) => d, text: () => "none", frameAnchor: "left", dx: wide ? 8 : 0, dy: wide ? 0 : 6, fill: BONE, stroke: "var(--title)", strokeWidth: 5 }),
      ...(wide ? [] : [Plot.text(causes, { y: (d) => d, text: (d) => d, frameAnchor: "left", dy: -34, fill: BONE })]),
    ],
  };
};
