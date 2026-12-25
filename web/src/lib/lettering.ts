/** The lettering of the game's title screen, as rows of box drawing characters. */
const GLYPHS: Record<string, string[]> = {
  F: ["███████╗", "██╔════╝", "█████╗  ", "██╔══╝  ", "██║     ", "╚═╝     "],
  L: ["██╗     ", "██║     ", "██║     ", "██║     ", "███████╗", "╚══════╝"],
  I: ["██╗", "██║", "██║", "██║", "██║", "╚═╝"],
  G: [" ██████╗ ", "██╔════╝ ", "██║  ███╗", "██║   ██║", "╚██████╔╝", " ╚═════╝ "],
  H: ["██╗  ██╗", "██║  ██║", "███████║", "██╔══██║", "██║  ██║", "╚═╝  ╚═╝"],
  T: ["████████╗", "╚══██╔══╝", "   ██║   ", "   ██║   ", "   ██║   ", "   ╚═╝   "],
  D: ["██████╗ ", "██╔══██╗", "██║  ██║", "██║  ██║", "██████╔╝", "╚═════╝ "],
  E: ["███████╗", "██╔════╝", "█████╗  ", "██╔══╝  ", "███████╗", "╚══════╝"],
  C: [" ██████╗", "██╔════╝", "██║     ", "██║     ", "╚██████╗", " ╚═════╝"],
  K: ["██╗  ██╗", "██║ ██╔╝", "█████╔╝ ", "██╔═██╗ ", "██║  ██╗", "╚═╝  ╚═╝"],
  "0": [" ██████╗ ", "██╔═══██╗", "██║   ██║", "██║   ██║", "╚██████╔╝", " ╚═════╝ "],
  "1": [" ██╗ ", "███║ ", "╚██║ ", " ██║ ", " ██║ ", " ╚═╝ "],
  "2": ["██████╗ ", "╚════██╗", " █████╔╝", "██╔═══╝ ", "███████╗", "╚══════╝"],
  "3": ["██████╗ ", "╚════██╗", " █████╔╝", " ╚═══██╗", "██████╔╝", "╚═════╝ "],
  "4": ["██╗  ██╗", "██║  ██║", "███████║", "╚════██║", "     ██║", "     ╚═╝"],
  "5": ["███████╗", "██╔════╝", "███████╗", "╚════██║", "███████║", "╚══════╝"],
  "6": [" ██████╗ ", "██╔════╝ ", "███████╗ ", "██╔═══██╗", "╚██████╔╝", " ╚═════╝ "],
  "7": ["███████╗", "╚════██║", "    ██╔╝", "   ██╔╝ ", "   ██║  ", "   ╚═╝  "],
  "8": [" █████╗ ", "██╔══██╗", "╚█████╔╝", "██╔══██╗", "╚█████╔╝", " ╚════╝ "],
  "9": [" █████╗ ", "██╔══██╗", "╚██████║", " ╚═══██║", " █████╔╝", " ╚════╝ "],
};

/** The outline each box drawing character draws in a cell of 10 by 20. */
const LINES: Record<string, string> = {
  "═": "M0 8h10M0 12h10",
  "║": "M3.5 0v20M6.5 0v20",
  "╗": "M0 8h6.5v12M0 12h3.5v8",
  "╝": "M0 12h6.5v-12M0 8h3.5v-8",
  "╔": "M10 8h-6.5v12M10 12h-3.5v8",
  "╚": "M10 12h-6.5v-12M10 8h-3.5v-8",
};

const move = (path: string, dx: number, dy: number): string =>
  path.replace(/M([\d.]+) ([\d.]+)/g, (_, x, y) => `M${Number(x) + dx} ${Number(y) + dy}`);

/** The two SVG paths of a word, blocks and outline, in a box of `width` by 120. */
export function letter(word: string): { width: number; blocks: string; outline: string } {
  let width = 0;
  let blocks = "";
  let outline = "";
  for (const char of word) {
    const glyph = GLYPHS[char];
    if (!glyph) throw new Error(`The lettering has no "${char}".\nFix: use only ${Object.keys(GLYPHS).join("")}.`);
    glyph.forEach((row, y) => {
      for (const run of row.matchAll(/█+/g)) {
        const w = run[0].length * 10;
        blocks += `M${width + run.index * 10} ${y * 20}h${w}v20h-${w}z`;
      }
      [...row].forEach((c, x) => { outline += move(LINES[c] ?? "", width + x * 10, y * 20); });
    });
    width += glyph[0]!.length * 10;
  }
  return { width, blocks, outline };
}
