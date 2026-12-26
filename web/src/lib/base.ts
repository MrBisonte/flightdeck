/** The base path GitHub Pages serves the site from. astro.config.ts is its one reader. */
export const BASE = "/flightdeck/";

/** The address of a page or file of this site, under the given base path. */
export function under(base: string, path: string): string {
  return base.replace(/\/*$/, "/") + path.replace(/^\/+/, "");
}
