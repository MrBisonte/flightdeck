import { failure } from "../lib/failure.ts";
import { raw, type Value } from "../lib/format.ts";
import type { Result } from "./duckdb.ts";

/** The most rows the page draws. The query itself has no limit. */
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
  box.tabIndex = 0;
  const el = document.createElement("table");
  el.className = "table";
  el.createTHead().append(row("th", columns, numeric));
  el.createTBody().append(...rows.slice(0, MAX_ROWS).map((r) => row("td", r.map(raw), numeric)));
  box.append(el);
  return box;
}

/** True once DuckDB has answered, so the next run downloads nothing but tables. */
let started = false;

async function run(box: HTMLElement, button: HTMLButtonElement): Promise<void> {
  const source = box.querySelector<HTMLElement>("[data-sql]")!;
  const status = box.querySelector<HTMLElement>("[role=status]")!;
  const result = box.querySelector<HTMLElement>(".result")!;
  const sql = source instanceof HTMLTextAreaElement ? source.value : source.textContent ?? "";
  if (!sql.trim()) {
    result.replaceChildren();
    status.textContent = "";
    return;
  }
  // A disabled button loses the focus of the keyboard, so the end of the run gives it back.
  const hadFocus = document.activeElement === button;
  button.disabled = true;
  status.textContent = started
    ? "DuckDB runs the query. To stop it, reload the page."
    : "DuckDB starts in this browser. The first run downloads about 9 MB.";
  try {
    // DuckDB is behind this import, so a page does not load it before a run.
    const { runSql } = await import("./duckdb.ts");
    const { columns, rows } = await runSql(sql);
    started = true;
    result.replaceChildren(table(columns, rows));
    // For a page that does more with the rows than draw them.
    result.dispatchEvent(new CustomEvent<Result>("rows", { detail: { columns, rows } }));
    const shown = rows.length > MAX_ROWS ? ` The table shows the first ${MAX_ROWS}.` : "";
    status.textContent = `This browser ran the query. Rows: ${rows.length}.${shown}`;
  } catch (error) {
    result.replaceChildren();
    status.textContent = `The query failed.\n${failure(error instanceof Error ? error.message : String(error))}`;
  } finally {
    button.disabled = false;
    if (hadFocus && document.activeElement === document.body) button.focus({ preventScroll: true });
  }
}

for (const box of document.querySelectorAll<HTMLElement>("[data-sql-box]")) {
  const button = box.querySelector("button")!;
  button.hidden = false;
  button.addEventListener("click", () => void run(box, button));
}
