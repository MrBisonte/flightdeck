import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync } from "node:fs";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { extname, join } from "node:path";
import { after, before, describe, test } from "node:test";
import { gzipSync } from "node:zlib";
import { chromium } from "playwright-core";
import { BASE as base } from "../src/lib/base.ts";
import { MOVED } from "../src/lib/moved.ts";
import { loadQueries, type Query } from "../src/lib/queries.ts";
import { read, type Tag } from "./html.ts";

/** The browser refuses a page, a script or an engine that comes with another type. */
const TYPES: Record<string, string> = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".svg": "image/svg+xml", ".wasm": "application/wasm" };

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

describe("the built site", () => {
  const out = mkdtempSync(join(tmpdir(), "flightdeck-site-"));
  let pages: { path: string; html: string; tags: Tag[]; texts: ReturnType<typeof read>["texts"] }[] = [];

  before(() => {
    execFileSync(process.execPath, ["node_modules/astro/bin/astro.mjs", "build", "--outDir", out], {
      env: { ...process.env, ASTRO_TELEMETRY_DISABLED: "1" }, stdio: "pipe",
    });
    const files = readdirSync(out, { recursive: true, encoding: "utf8" }).map((f) => f.replaceAll("\\", "/")).filter((f) => f.endsWith(".html"));
    pages = files.filter((f) => !MOVED.some(({ file }) => file === f)).map((f) => {
      const html = readFileSync(join(out, f), "utf8");
      return { path: f.replace("index.html", ""), html, ...read(html) };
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
    const files = new Set([target(base + page.path, "")]);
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
      // The canonical link names the page itself, and a browser does not load it.
      if (a.rel === "canonical") continue;
      const address = name === "link" || name === "use" ? a.href : a.src;
      if (address && !/^(data:|#)/.test(address)) follow(address, page.path);
      if (name === "script" || name === "style") scan(text, base + page.path);
    }
    return files;
  }

  test("the site has the pages of the menu, the page for a wrong address and no other", () => {
    assert.deepEqual(pages.map((p) => p.path).sort(), [...PAGES, "404.html"].sort());
  });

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

  test("a link to a page needs no redirect", () => {
    for (const page of pages) for (const { attributes: a } of page.tags.filter((t) => t.name === "a" && t.attributes.href?.startsWith(base))) {
      assert.match(a.href!.replace(/[?#].*$/, ""), /\/$|\.\w+$/, `${page.path}: ${a.href}`);
    }
  });

  test("every old address leads to a page and section that exist", () => {
    for (const { file, rest } of MOVED) {
      const html = readFileSync(join(out, file), "utf8");
      const link = read(html).tags.find((t) => t.name === "a")!.attributes.href!;
      const [address, section] = link.split("#") as [string, string?];
      const page = read(readFileSync(target(address, file), "utf8"));
      assert.ok(page.tags.some((t) => t.name === "main"), `${file} leads to another redirect`);
      if (section) assert.ok(page.tags.some((t) => t.attributes.id === section), `${file}: ${link} has no such section`);
      assert.ok(html.includes(`location.replace(${JSON.stringify(link)}`), file);
      assert.equal(html.includes("location.hash"), rest === "keep", `${file}: an Explore link holds its query after the #`);
    }
  });

  test("a shared link shows a name, a sentence and a picture", () => {
    for (const page of pages) {
      const meta = (property: string) => page.tags.find((t) => t.name === "meta" && t.attributes.property === property)?.attributes.content;
      assert.ok(meta("og:title") && meta("og:description"), page.path);
      const picture = readFileSync(target(new URL(meta("og:image")!).pathname, page.path));
      assert.deepEqual([picture.readUInt32BE(16), picture.readUInt32BE(20)], [1200, 630], "the size that the page promises");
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

  test("a reader presses Run on Explore, and the browser shows the rows", { timeout: 120_000 }, async (t) => {
    const server = createServer((request, response) => {
      const file = join(out, decodeURI(new URL(request.url!, "http://x").pathname).slice(base.length));
      const found = existsSync(file) && statSync(file).isDirectory() ? join(file, "index.html") : file;
      if (!existsSync(found)) return void response.writeHead(404).end();
      response.writeHead(200, { "content-type": TYPES[extname(found)] ?? "application/octet-stream" }).end(readFileSync(found));
    });
    await new Promise<void>((ready) => server.listen(0, "127.0.0.1", ready));
    t.after(() => server.close());
    // The Chrome of this computer. CHROME_PATH names another one.
    const { CHROME_PATH } = process.env;
    const browser = await chromium.launch(CHROME_PATH ? { executablePath: CHROME_PATH } : { channel: "chrome" });
    t.after(() => browser.close());

    const page = await browser.newPage();
    const own = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
    const faults: string[] = [];
    page.on("pageerror", (error) => faults.push(String(error)));
    page.on("request", (r) => { if (!r.url().startsWith(own) && !/^(blob|data):/.test(r.url())) faults.push(`asks another host: ${r.url()}`); });
    page.on("response", (r) => { if (r.status() >= 400) faults.push(`${r.status()} ${r.url()}`); });

    await page.goto(`${own}${base}explore/`);
    const box = page.locator("[data-sql-box]").first();
    const { runs } = (await loadQueries("home")).run_total!.rows[0]!;
    await box.locator("textarea").fill("SELECT count(*) AS runs FROM fact_run");
    await box.locator("[data-run]").click();
    await box.locator(".result td, [role=status]:text('The query failed')").first().waitFor({ timeout: 90_000 });
    assert.match(await box.locator("[role=status]").innerText(), /^This browser ran the query/);
    assert.deepEqual(await box.locator(".result :is(th, td)").allTextContents(), ["runs", String(runs)]);

    await box.locator("textarea").fill("SELECT no_such_column FROM fact_run");
    await box.locator("[data-run]").click();
    await box.getByText("The query failed.").waitFor({ timeout: 30_000 });
    assert.equal(await box.locator(".result td").count(), 0, "a failed query leaves no old rows");
    assert.deepEqual(faults, []);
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
