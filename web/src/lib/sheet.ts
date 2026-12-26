import raw from "../assets/sprites.svg?raw";

/** The id of every drawing in the sprite sheet. */
export const SHEET: ReadonlySet<string> = new Set([...raw.matchAll(/<symbol id="(\w+)"/g)].map((m) => m[1]!));
