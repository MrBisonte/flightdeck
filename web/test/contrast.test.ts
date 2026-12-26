import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

const css = readFileSync("src/styles/tokens.css", "utf8");

function luminance(token: string): number {
  const hex = new RegExp(`--${token}:\\s*#([0-9a-f]{6});`).exec(css)?.[1];
  assert.ok(hex, `tokens.css has no six digit colour --${token}`);
  const [r, g, b] = [0, 2, 4].map((i) => {
    const v = parseInt(hex.slice(i, i + 2), 16) / 255;
    return v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4;
  }) as [number, number, number];
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

function atLeast(floor: number, ink: string, ground: string): void {
  const [light, dark] = [luminance(ink), luminance(ground)].sort((a, b) => b - a) as [number, number];
  const ratio = (light + 0.05) / (dark + 0.05);
  assert.ok(ratio >= floor, `--${ink} on --${ground} is ${ratio.toFixed(2)}, under ${floor}`);
}

const GROUNDS = ["title", "forest", "castle", "lair", "bastion", "panel", "selected", "refused-ground"];

test("every ink reads as text on every ground", () => {
  for (const ink of ["bone", "bone-dim", "phosphor", "gold", "refused"]) for (const ground of GROUNDS) atLeast(4.5, ink, ground);
});

test("the button text reads in each state", () => {
  for (const ground of ["phosphor", "button-hover", "bone-dim"]) atLeast(4.5, "button-ink", ground);
});

test("every chart mark stands out from every ground", () => {
  for (const mark of ["crow", "skeleton", "soldier", "bolt", "ice", "fight-won", "fight-lost"]) for (const ground of GROUNDS) atLeast(3, mark, ground);
});
