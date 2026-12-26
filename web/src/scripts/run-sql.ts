import { outcome } from "../lib/explore.ts";
import { failure } from "../lib/failure.ts";
import { raw, type Value } from "../lib/format.ts";
import type { Result } from "./duckdb.ts";

// DuckDB is behind this import, so a page does not load it before a run.
const engine = () => import("./duckdb.ts");

/** The most rows the page draws. */
const MAX_ROWS = 200;

function row(tag: "th" | "td", values: string[], numeric: boolean[]): HTMLTableRowElement {
  const tr = document.createElement("tr");
  values.forEach((value, i) => {
    const cell = document.createElement(tag);
    cell.textContent = value;
    if (numeric[i]) cell.className = "n";
    tr.append(cell);
  });
  return tr;
}

function table(columns: string[], rows: Value[][]): HTMLElement {
  const numeric = columns.map((_, i) => rows.some((r) => typeof r[i] === "number"));
  const box = document.createElement("div");
  box.className = "scroll";
  // The keyboard scrolls the box, so it takes the focus and needs a name.
  box.tabIndex = 0;
  box.setAttribute("role", "region");
  box.setAttribute("aria-label", "Result of the query");
  const el = document.createElement("table");
  el.className = "table";
  el.createTHead().append(row("th", columns, numeric));
  el.createTBody().append(...rows.slice(0, MAX_ROWS).map((r) => row("td", r.map(raw), numeric)));
  box.append(el);
  return box;
}

/** True once DuckDB has answered, so the next run downloads nothing but tables. */
let started = false;

/** The parts of one box. */
function partsOf(box: HTMLElement) {
  const find = <T extends HTMLElement>(selector: string): T => box.querySelector<T>(selector)!;
  return {
    source: find("[data-sql]"), run: find<HTMLButtonElement>("[data-run]"), stop: find<HTMLButtonElement>("[data-stop]"),
    status: find("[role=status]"), result: find(".result"),
  };
}
type Parts = ReturnType<typeof partsOf>;

function show({ status, result }: Parts, answer: Result): void {
  result.replaceChildren(table(answer.columns, answer.rows));
  // For a page that does more with the rows than draw them.
  result.dispatchEvent(new CustomEvent<Result>("rows", { detail: answer }));
  status.textContent = outcome({ ...answer, rows: answer.rows.length }, MAX_ROWS);
}

function fail({ status, result }: Parts, error: unknown): void {
  result.replaceChildren();
  const { name, message } = error instanceof Error ? error : new Error(String(error));
  status.textContent = name === "AbortError" ? message : `The query failed.\n${failure(message)}`;
}

async function run(parts: Parts): Promise<void> {
  const { source, run: button, stop, status, result } = parts;
  const sql = source instanceof HTMLTextAreaElement ? source.value : source.textContent ?? "";
  if (!sql.trim()) {
    result.replaceChildren();
    status.textContent = "";
    return;
  }
  const stopped = new AbortController();
  const end = () => stopped.abort(new DOMException("You stopped the query before it started.", "AbortError"));
  stop.addEventListener("click", end);
  // A disabled or hidden button loses the focus of the keyboard, so the end of the run gives it back.
  const hadFocus = document.activeElement === button;
  button.disabled = true;
  stop.hidden = false;
  status.textContent = started ? "DuckDB runs the query." : "DuckDB starts in this browser. The first run downloads about 9 MB.";
  try {
    const { runSql } = await engine();
    show(parts, await runSql(sql, stopped.signal));
    started = true;
  } catch (error) {
    fail(parts, error);
  } finally {
    stop.removeEventListener("click", end);
    const stopHadFocus = document.activeElement === stop;
    button.disabled = false;
    stop.hidden = true;
    if (stopHadFocus || (hadFocus && document.activeElement === document.body)) button.focus({ preventScroll: true });
  }
}

for (const box of document.querySelectorAll<HTMLElement>("[data-sql-box]")) {
  const parts = partsOf(box);
  parts.run.hidden = false;
  parts.run.addEventListener("click", () => void run(parts));
}
