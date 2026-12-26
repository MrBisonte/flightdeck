/** The addresses of the site before December 2026, and where each one went. */
import { PAGES } from "./site.ts";

interface Moved {
  /** The file that answers the old address. GitHub Pages serves `game.html` for `/game` too. */
  file: string;
  to: string;
  /** What follows `#` or `?` in the old link. An Explore link holds a query there. */
  rest: "keep" | "drop";
}

const OLD_PAGES: Moved[] = [
  { file: "overview.html", to: "/trust", rest: "drop" },
  { file: "four-clocks.html", to: "/trust#clocks", rest: "drop" },
  { file: "game.html", to: "/play", rest: "drop" },
  { file: "players.html", to: "/play#runs", rest: "drop" },
  { file: "governance.html", to: "/explore#tables-reference", rest: "drop" },
  { file: "explore.html", to: "/explore", rest: "keep" },
];

/** The new site stood under /next/ while the old one was still at the main address. */
const PREVIEW: Moved[] = PAGES.map(({ path }) => ({ file: `next${path}/index.html`.replace("//", "/"), to: path, rest: "keep" }));

export const MOVED: readonly Moved[] = [...OLD_PAGES, ...PREVIEW];

/** A page that sends its reader on. Without JavaScript it still does, and shows a link. */
export function movedPage(target: string, rest: Moved["rest"]): string {
  const next = rest === "keep" ? `${JSON.stringify(target)} + location.search + location.hash` : JSON.stringify(target);
  return `<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>This page moved | flightdeck</title>
<link rel="canonical" href="${target}">
<script>location.replace(${next});</script>
<noscript><meta http-equiv="refresh" content="0; url=${target}"></noscript>
<p>This page moved. <a href="${target}">Open the new page</a>.</p>
</html>
`;
}
