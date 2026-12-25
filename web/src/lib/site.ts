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
  source: "https://github.com/MrBisonte/flightdeck",
  gameSource: "https://github.com/MrBisonte/crow-archer",
} as const;

/** The address of a page or public file of this site, for example `url("/play")`. */
export const url = (path: string): string => under(import.meta.env.BASE_URL, path);
