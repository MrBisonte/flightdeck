import { under } from "./base.ts";

/** The five pages, in menu order. The header reads this list. */
export const PAGES = [
  { label: "Home", path: "/" },
  { label: "Play", path: "/play" },
  { label: "Trust", path: "/trust" },
  { label: "Tuning", path: "/tuning" },
  { label: "Explore", path: "/explore" },
] as const;

/** The places outside this site that pages link to. */
export const LINKS = {
  game: "https://mrbisonte.github.io/crow-archer/",
  /** The game with the recorder on. The game shows a notice first, and this site publishes the run. */
  gameRecorded: "https://mrbisonte.github.io/crow-archer/?rec=1",
  source: "https://github.com/MrBisonte/flightdeck",
  gameSource: "https://github.com/MrBisonte/crow-archer",
} as const;

/** The address of a page or public file of this site, for example `url("/play")`.
 *  A page gets the slash at the end that GitHub Pages would else add with a redirect. */
export function url(path: string): string {
  const [, page, rest] = /^([^?#]*)(.*)$/.exec(path)!;
  const isPage = page !== "/" && PAGES.some((p) => p.path === page);
  return under(import.meta.env.BASE_URL, isPage ? `${page}/${rest}` : path);
}
