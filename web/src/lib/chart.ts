import * as Plot from "@observablehq/plot";
import { SvgDocument } from "./svg-document.ts";

/** The widths every chart is drawn at: a page, a card and a phone. Chart.astro shows the one that fits. */
export const WIDTHS = { wide: 880, middle: 480, narrow: 330 } as const;

/** Which of the drawings is asked for. */
export type Size = keyof typeof WIDTHS;

/** The options of `Plot.plot` for one size, so a narrow chart can use fewer ticks. */
export type Draw = (size: Size) => Plot.PlotOptions;

/** Draw one chart as SVG text. The alternative text says what the chart shows. */
export function drawChart(size: Size, draw: Draw, alt: string): string {
  const svg = Plot.plot({
    ...draw(size),
    // One fixed class, so two builds of the same data give the same HTML.
    className: "plot",
    width: WIDTHS[size],
    // A legend from Plot is HTML outside the SVG. Chart.astro draws the legend.
    figure: false,
    document: new SvgDocument() as unknown as Document,
    ariaLabel: alt,
  });
  svg.setAttribute("role", "img");
  // Plot names each group of marks, for example "bar". A group has no role, so ARIA allows it no
  // name, and `alt` is the text of the whole drawing.
  return String(svg).replace(/(<g\b[^>]*?) aria-label="[^"]*"/g, "$1");
}
