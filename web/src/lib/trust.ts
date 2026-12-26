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

/** One bar per cause, in the order of the query. The count and the longest silence stand after the bar. */
export const drawSilences = (silences: Query, unexplained: string): Draw => (size) => {
  const causes = silences.rows.map((r) => String(r.cause));
  const wide = size === "wide";
  const most = Math.max(1, ...silences.rows.map((r) => Number(r.silences)));
  /** On a card or a phone the name of the cause stands over its bar. */
  const under = wide ? 0 : 9;
  return {
    height: causes.length * (wide ? 40 : 58),
    marginLeft: wide ? 300 : 0,
    marginRight: 190,
    marginTop: 0,
    marginBottom: 0,
    x: { axis: null, domain: [0, most] },
    y: { axis: wide ? "left" : null, label: null, tickSize: 0, domain: causes, padding: 0 },
    marks: [
      Plot.barX(silences.rows, {
        x: "silences", y: "cause", insetTop: wide ? 10 : 28, insetBottom: 10,
        fill: { value: (r) => (r.cause === unexplained ? "var(--gold)" : "var(--crow)"), scale: null },
      }),
      Plot.text(silences.rows, {
        x: "silences", y: "cause", text: (r) => (r.longest === null ? String(r.silences) : `${r.silences}, longest ${r.longest}`),
        textAnchor: "start", dx: 8, dy: under, fill: BONE, fontWeight: 700,
      }),
      ...(wide ? [] : [Plot.text(causes, { y: (d) => d, text: (d) => d, frameAnchor: "left", dy: -14, fill: BONE })]),
    ],
  };
};
