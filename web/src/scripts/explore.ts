import { csv, fragment, matches, sqlIn } from "../lib/explore.ts";

const find = <T extends HTMLElement>(selector: string): T => document.querySelector<T>(selector)!;

const section = find("#run");
const editor = find<HTMLTextAreaElement>("#sql");
const note = find("#run .note");
const status = find("#run [role=status]");
const result = find("#run .result");
const act = find("#run .act");
const run = act.querySelector("button")!;
const save = find<HTMLButtonElement>("[data-csv]");

/** The SQL of the last press, because the reader can edit while it runs. */
let ran = "";
let ranFromButton = false;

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

/** Run the SQL of the shown result again, because the page keeps only the rows it draws. */
async function saveCsv(): Promise<void> {
  save.disabled = true;
  try {
    const { runSql } = await import("./duckdb.ts");
    const { columns, rows } = await runSql(ran);
    const link = document.createElement("a");
    link.href = URL.createObjectURL(new Blob([csv(columns, rows)], { type: "text/csv" }));
    link.download = "flightdeck.csv";
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 60_000);
  } catch (error) {
    note.textContent = `The file was not saved. ${error instanceof Error ? error.message : String(error)}`;
  } finally {
    save.disabled = false;
  }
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
  ranFromButton = document.activeElement === run;
  note.textContent = ran.trim() ? "" : "The editor is empty. Write SQL, or take a question below.";
});
new MutationObserver(() => {
  save.hidden = !result.querySelector("th");
  if (!save.hidden && ran !== editor.value) note.textContent = "The SQL changed during the run. The result is from the SQL before the change.";
}).observe(result, { childList: true });

// The run disables the button, and a disabled button loses the focus of the keyboard.
new MutationObserver(() => {
  if (!run.disabled && ranFromButton && document.activeElement === document.body) run.focus({ preventScroll: true });
}).observe(run, { attributeFilter: ["disabled"] });

editor.addEventListener("keydown", (event) => {
  if (event.key !== "Enter" || !(event.ctrlKey || event.metaKey)) return;
  event.preventDefault();
  // A click on a disabled button does nothing, so a second press waits for the first run.
  run.click();
});
find("[data-copy]").addEventListener("click", () => void copyLink());
save.addEventListener("click", () => void saveCsv());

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
