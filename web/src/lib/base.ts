/** The base path GitHub Pages serves the site from, when SITE_BASE is not set. */
export const DEFAULT_BASE = "/flightdeck/";

/**
 * Turn SITE_BASE into a path with one slash at each end.
 *
 * Git Bash on Windows rewrites a value that starts with a slash into a file
 * path, so `flightdeck/next` is accepted as well as `/flightdeck/next/`.
 */
export function parseBase(value: string | undefined): string {
  if (!value) return DEFAULT_BASE;
  const parts = value.split("/").filter(Boolean);
  const bad = parts.find((part) => !/^[\w-]+$/.test(part));
  if (bad) {
    throw new Error(`SITE_BASE has the segment "${bad}". Use letters, digits, "-" and "_", for example flightdeck/next.`);
  }
  return parts.length ? `/${parts.join("/")}/` : "/";
}

/** The address of a page or file of this site, under the given base path. */
export function under(base: string, path: string): string {
  return base.replace(/\/*$/, "/") + path.replace(/^\/+/, "");
}
