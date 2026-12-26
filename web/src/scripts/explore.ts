import { csv, fragment, matches, sqlIn } from "../lib/explore.ts";
import type { Result } from "./duckdb.ts";

const find = <T extends HTMLElement>(selector: string): T => document.querySelector<T>(selector)!;

const section = find("#run");
const editor = find<HTMLTextAreaElement>("#sql");
const note = find("#run .note");
const status = find("#run [role=status]");
const result = find("#run .result");
const act = find("#run .act");
const run = find<HTMLButtonElement>("#run [data-run]");
const save = find<HTMLButtonElement>("[data-csv]");

/** The SQL of the last press, because the reader can edit while it runs. */
let ran = "";
/** The last result. The page draws only the first of its rows. */
let last: Result = { columns: [], rows: [], more: false, statements: 0 };

/** Put SQL in the editor. The reader decides whether to run it. */
function open(sql: string, message: string): void {
  editor.value = sql;
  result.replaceChildren();
  status.textContent = "";
  note.textContent = message;
}

function openFromLink(): void {
  const sql = sqlIn(location.hash);
  if (sql) open(sql, "This SQL came with the link. Read it, then run it.");
}

async function copyLink(): Promise<void> {
  // The address bar gets the link too, for a browser that refuses the clipboard.
  history.replaceState(null, "", fragment(editor.value));
  note.textContent = await navigator.clipboard.writeText(location.href).then(
    () => "The link is on the clipboard.",
    () => "This browser did not allow the copy. The link is in the address bar.",
  );
}

function saveCsv(): void {
  const link = document.createElement("a");
  link.href = URL.createObjectURL(new Blob([csv(last.columns, last.rows)], { type: "text/csv" }));
  link.download = "flightdeck.csv";
  link.click();
  setTimeout(() => URL.revokeObjectURL(link.href), 60_000);
}

function filterTables(filter: string): void {
  let shown = 0;
  for (const group of document.querySelectorAll<HTMLElement>("#tables [data-group]")) {
    const tables = [...group.querySelectorAll<HTMLElement>("[data-table]")];
    for (const table of tables) {
      const words = [...table.querySelectorAll("summary data, .about, .names")].map((part) => part.textContent);
      table.hidden = !matches(filter, words.join(" "));
    }
    const left = tables.filter((table) => !table.hidden).length;
    group.hidden = left === 0;
    shown += left;
  }
  find("#tables .filter span").textContent = shown === 0 ? "No table has this text." : filter.trim() && `Tables found: ${shown}`;
}

run.addEventListener("click", () => {
  ran = editor.value;
  note.textContent = ran.trim() ? "" : "The editor is empty. Write SQL, or take a question below.";
});
result.addEventListener("rows", (event) => {
  last = (event as CustomEvent<Result>).detail;
  if (last.more) note.textContent = `The CSV has the first ${last.rows.length.toLocaleString("en-GB")} rows only.`;
});
new MutationObserver(() => {
  save.hidden = !result.querySelector("th");
  if (!save.hidden && ran !== editor.value) note.textContent = "The SQL changed during the run. The result is from the SQL before the change.";
}).observe(result, { childList: true });

editor.addEventListener("keydown", (event) => {
  if (event.key !== "Enter" || !(event.ctrlKey || event.metaKey)) return;
  event.preventDefault();
  // A click on a disabled button does nothing, so a second press waits for the first run.
  run.click();
});
find("[data-copy]").addEventListener("click", () => void copyLink());
save.addEventListener("click", saveCsv);

for (const button of document.querySelectorAll<HTMLButtonElement>("[data-open-sql]")) {
  button.hidden = false;
  button.addEventListener("click", () => {
    open(button.dataset.openSql!, "");
    section.scrollIntoView();
    // Not the editor: a phone would open its keyboard over the page.
    run.focus({ preventScroll: true });
  });
}

const filter = find<HTMLInputElement>("#filter");
filter.addEventListener("input", () => filterTables(filter.value));
filter.parentElement!.hidden = false;

const tools = find("#run .tools");
act.append(tools);
tools.hidden = false;
find("#run .keys").hidden = false;

addEventListener("hashchange", openFromLink);
openFromLink();
