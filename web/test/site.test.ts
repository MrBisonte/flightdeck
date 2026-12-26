import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, test } from "node:test";
import { gzipSync } from "node:zlib";
import { loadQueries, type Query } from "../src/lib/queries.ts";
import { read, type Tag } from "./html.ts";

/** The most a first view may weigh, compressed. */
const LIMIT = 500_000;
const PAGES = ["", "play/", "trust/", "tuning/", "explore/"];

const queries = new Map<string, Promise<Record<string, Query>>>();
async function rerun(id: string): Promise<Query> {
  const [file, name] = id.split("/") as [string, string];
  if (!queries.has(file)) queries.set(file, loadQueries(file));
  return (await queries.get(file)!)[name]!;
}

/** Fail unless the text shows the value. A shown number may be rounded. */
function assertShows(shown: string, value: Query["rows"][number][string] | undefined, where: string): void {
  if (typeof value !== "number") {
    const words = value === null ? "n/a" : value === true ? "yes" : value === false ? "no" : value;
    return assert.equal(shown, words, where);
  }
  const digits = /^-?[\d,]+(?:\.(\d+))?(?=$| |%)/.exec(shown);
  assert.ok(digits, `${where}: "${shown}" is not a number`);
  const half = 0.5 * 10 ** -(digits[1]?.length ?? 0);
  assert.ok(Math.abs(Number(digits[0].replaceAll(",", "")) - value) <= half + 1e-9, `${where}: the page shows ${shown}, the query gives ${value}`);
}

const inside = (outside: Tag[], ...names: string[]) => outside.some((t) => names.includes(t.name));

for (const base of ["/flightdeck/", "/flightdeck/next/"]) {
  describe(`the site under ${base}`, () => {
    const out = mkdtempSync(join(tmpdir(), "flightdeck-site-"));
    let pages: { path: string; html: string; tags: Tag[]; texts: ReturnType<typeof read>["texts"] }[] = [];

    before(() => {
      execFileSync(process.execPath, ["node_modules/astro/bin/astro.mjs", "build", "--outDir", out], {
        env: { ...process.env, SITE_BASE: base.slice(1, -1), ASTRO_TELEMETRY_DISABLED: "1" }, stdio: "pipe",
      });
      pages = readdirSync(out, { recursive: true, encoding: "utf8" }).filter((f) => f.endsWith("index.html")).map((f) => {
        const html = readFileSync(join(out, f), "utf8");
        return { path: f.replaceAll("\\", "/").replace("index.html", ""), html, ...read(html) };
      });
    });
    after(() => rmSync(out, { recursive: true, force: true }));

    /** The file an address of this site serves, or a failure. */
    function target(address: string, from: string): string {
      assert.ok(address.startsWith(base), `${from}: ${address} is outside ${base}`);
      const file = join(out, decodeURI(address.slice(base.length).replace(/[?#].*$/, "")));
      const found = existsSync(file) && statSync(file).isDirectory() ? join(file, "index.html") : file;
      assert.ok(existsSync(found), `${from}: ${address} does not exist`);
      return found;
    }

    /** Every file a browser loads for the first view, the page included. */
    function firstView(page: (typeof pages)[number]): Set<string> {
      const files = new Set([join(out, page.path, "index.html")]);
      const follow = (address: string, from: string) => {
        const file = target(address, from);
        if (files.has(file)) return;
        files.add(file);
        if (/\.(css|js)$/.test(file)) scan(readFileSync(file, "utf8"), address);
      };
      // A dynamic import() is not a match: the browser loads that file later.
      const scan = (source: string, from: string) => {
        for (const m of source.matchAll(/url\(["']?([^"')]+)|(?:\bfrom|\bimport)\s*["']([^"']+)["']/g)) {
          const address = m[1] ?? m[2]!;
          if (!address.startsWith("data:")) follow(new URL(address, `http://x${from}`).pathname, from);
        }
      };
      for (const { name, attributes: a, text } of page.tags) {
        const address = name === "link" || name === "use" ? a.href : a.src;
        if (address && !/^(data:|#)/.test(address)) follow(address, page.path);
        if (name === "script" || name === "style") scan(text, base + page.path);
      }
      return files;
    }

    test("every page of the menu exists, shows the menu and marks itself", () => {
      for (const path of PAGES) {
        const page = pages.find((p) => p.path === path);
        assert.ok(page, `/${path} is missing`);
        const links = page.tags.filter((t) => t.name === "a" && inside(t.outside, "nav") && inside(t.outside, "header"));
        assert.deepEqual(links.map((l) => l.text), ["Home", "Play", "Trust", "Tuning", "Explore"]);
        const here = links.filter((l) => l.attributes["aria-current"] === "page").map((l) => l.attributes.href!.replace(/\/?$/, "/"));
        assert.deepEqual(here, [base + path]);
      }
    });

    test("every link inside the site resolves, with its section", () => {
      for (const page of pages) for (const { attributes: a } of page.tags.filter((t) => t.name === "a")) {
        assert.ok(a.href, `${page.path} has a link with no address`);
        if (/^https:/.test(a.href)) continue;
        const [address, section] = a.href.split("#") as [string, string?];
        const html = address ? readFileSync(target(address, page.path), "utf8") : page.html;
        if (section) assert.ok(read(html).tags.some((t) => t.attributes.id === section), `${page.path}: ${a.href} has no such section`);
      }
    });

    test("every number from a query equals that query", async () => {
      let checked = 0;
      for (const page of pages) for (const { name, attributes: a, text } of page.tags.filter((t) => "data-column" in t.attributes)) {
        const query = await rerun(a["data-query"]!);
        const value = query.rows[Number(a["data-row"])]?.[a["data-column"]!];
        const where = `/${page.path} ${query.id}, ${a["data-column"]}, row ${a["data-row"]}`;
        assertShows(text, value, where);
        if (name === "data") assert.equal(a.value, String(value), where);
        checked++;
      }
      assert.ok(checked > 80, `only ${checked} values were checked`);
    });

    test("every table has every row of its query", async () => {
      for (const page of pages) for (const table of page.tags.filter((t) => t.name === "table")) {
        const rows = page.tags.filter((t) => t.name === "tr" && t.outside.includes(table) && inside(t.outside, "tbody"));
        assert.equal(rows.length, (await rerun(table.attributes["data-query"]!)).rows.length, `/${page.path} ${table.attributes["data-query"]}`);
      }
    });

    test("the numbers of a chart have headings that a person wrote", () => {
      for (const page of pages) for (const head of page.tags.filter((t) => t.name === "th" && inside(t.outside, "figure"))) {
        assert.match(head.text, /^[A-Z]/, `/${page.path}: the heading "${head.text}" is a column name`);
      }
    });

    test("no page has a number that a person typed", () => {
      for (const page of pages) for (const { text, outside } of page.texts) {
        if (!/\d/.test(text) || !inside(outside, "main") || inside(outside, "pre", "svg", "textarea")) continue;
        const marked = outside.some((t) => "data-column" in t.attributes || "data-fixed" in t.attributes);
        assert.ok(marked, `/${page.path}: "${text.trim()}" has a number with no query. Use Num, or data-fixed for a number that is not data.`);
      }
    });

    test("the first view of every page asks for no DuckDB file and no data", () => {
      for (const page of pages) for (const file of firstView(page)) {
        assert.doesNotMatch(file.slice(out.length), /duckdb|\.wasm$|\.parquet$|[\\/]data[\\/]/i, `/${page.path}`);
        // The bundler can put DuckDB inside another script, so its name is not enough.
        if (file.endsWith(".js")) assert.doesNotMatch(readFileSync(file, "utf8"), /\.wasm/, `/${page.path} ${file}`);
      }
    });

    test("the first view of every page is under the limit", (t) => {
      for (const page of pages) {
        const size = [...firstView(page)].reduce((sum, f) => sum + (f.endsWith(".png") ? statSync(f).size : gzipSync(readFileSync(f)).length), 0);
        t.diagnostic(`/${page.path} ${(size / 1000).toFixed(1)} KB`);
        assert.ok(size < LIMIT, `/${page.path} is ${size} bytes`);
      }
    });

    test("the files the run button asks for are in the site", () => {
      const tables = JSON.parse(readFileSync(target(`${base}data/index.json`, "run"), "utf8")) as string[];
      assert.ok(tables.includes("fact_run"));
      for (const name of tables) target(`${base}data/${name}.parquet`, "run");
      const assets = readdirSync(join(out, "_astro")).join("\n");
      assert.match(assets, /duckdb-eh.*\.wasm/);
      assert.match(assets, /duckdb-browser-eh\.worker.*\.js/);
    });

    test("every chart has its alternative text and a table of its numbers", () => {
      for (const page of pages) for (const chart of page.tags.filter((t) => t.name === "figure")) {
        const parts = page.tags.filter((t) => t.outside.includes(chart));
        const drawings = parts.filter((t) => t.name === "svg" && t.attributes.role === "img");
        assert.equal(drawings.length, 3, `/${page.path}`);
        assert.ok(drawings.every((d) => d.attributes["aria-label"]), `/${page.path}`);
        assert.ok(parts.some((t) => t.name === "table"), `/${page.path}`);
      }
    });
  });
}
