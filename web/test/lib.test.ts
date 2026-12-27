import assert from "node:assert/strict";
import { test } from "node:test";
import * as Plot from "@observablehq/plot";
import { under } from "../src/lib/base.ts";
import { drawChart } from "../src/lib/chart.ts";
import { raw, show } from "../src/lib/format.ts";
import { letter } from "../src/lib/lettering.ts";

test("an address stays under the base path", () => {
  assert.equal(under("/flightdeck/", "/play/"), "/flightdeck/play/");
  assert.equal(under("/flightdeck", "data/index.json"), "/flightdeck/data/index.json");
});

test("a value reads as a person writes it", () => {
  assert.equal(show(1546), "1,546");
  assert.equal(show(93.7), "93.7");
  assert.equal(show(0.0034), "0.0034", "a small number never reads as zero");
  assert.equal(show(-0.0034), "-0.0034");
  assert.equal(show(0.0034, { digits: 1 }), "0.0");
  assert.equal(show(2, { digits: 1, unit: "s" }), "2.0 s");
  assert.equal(show(80, { unit: "%" }), "80%");
  assert.equal(show(true), "yes");
  assert.equal(show(null), "n/a");
});

test("the lettering has every digit and names a character it lacks", () => {
  assert.ok(letter("0123456789").width > 0);
  assert.throws(() => letter("A"), /has no "A"/);
});

const rows = [{ hero: "a & <b>", kills: 5 }, { hero: "c", kills: 8 }];

test("a chart is SVG text with its alternative text, marks and escaped labels", () => {
  const svg = drawChart("narrow", () => ({ marks: [Plot.barX(rows, { x: "kills", y: "hero", fill: "var(--crow)" })] }), 'Kills "per" hero');
  assert.match(svg, /^<svg [^>]*aria-label="Kills &quot;per&quot; hero" role="img"/);
  assert.equal(svg.match(/<rect /g)?.length, 2);
  assert.match(svg, /fill="var\(--crow\)"/);
  assert.match(svg, />a &amp; &lt;b&gt;</);
});

test("only the drawing has a name, because a group of marks may have none", () => {
  const svg = drawChart("wide", () => ({ marks: [Plot.barX(rows, { x: "kills", y: "hero" }), Plot.ruleX([0])] }), "x");
  assert.deepEqual(svg.match(/aria-label="[^"]*"/g), ['aria-label="x"']);
});

test("a chart has a drawing for a wide page, a card and a phone", () => {
  const widths = (["wide", "middle", "narrow"] as const).map((size) => {
    const svg = drawChart(size, () => ({ marks: [Plot.ruleX([0])] }), "x");
    return Number(/ width="(\d+)"/.exec(svg)?.[1]);
  });
  assert.deepEqual(widths, [880, 480, 330]);
});

test("a chart keeps the inline style a page asks for", () => {
  const svg = drawChart("wide", () => ({ style: { fontSize: "18px" }, marks: [Plot.ruleX([0])] }), "x");
  assert.match(svg, /style="font-size:18px"/);
});

test("a chart that needs a pointer stops the build with the fix", () => {
  assert.throws(() => drawChart("wide", () => ({ marks: [Plot.barX(rows, { x: "kills", y: "hero", tip: true })] }), "x"), /Use the title channel/);
});

test("a value of a reader's own query has no separator and no binary noise", () => {
  assert.deepEqual([2026, 0.003, 0.1 + 0.2, 1234567.891, 1788000000000, null, "a"].map(raw),
    ["2026", "0.003", "0.3", "1234567.891", "1788000000000", "n/a", "a"]);
});
