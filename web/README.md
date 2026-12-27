# web: the flightdeck site

```
 warehouse/curated/*.parquet          src/queries/play.sql
   |  ./demo.sh build writes it         |  -- name: runs
   |                                    v
   |                     loadQueries("play") -> DuckDB CLI 2.0.1
   |                                    |
   |                                    v
   |                     src/pages/play.astro -> dist/play/index.html
   |                                             numbers, tables, SVG charts
   v
 dist/data/*.parquet  <--- "Run this SQL" ---  DuckDB-WASM 1.32.0
                           loads on the first press only
```

- Astro writes plain HTML files. A page is complete with JavaScript off.
- A page names one query file. The build stops when a query fails.
- The base path is `/flightdeck/`, from `src/lib/base.ts`.
- `src/lib/moved.ts` lists the old addresses. Each one gets a small file that sends the reader on.

## Commands

Run `./demo.sh build` in the repository root first. Then, in `web/`:

| Command | Does |
|---|---|
| `npm ci` | Installs the pinned packages |
| `npm run dev` | Serves the site. Reload the page after a change to a query |
| `npm run check` | Checks the types |
| `npm test` | Builds the site and checks it. One test needs Chrome. `CHROME_PATH` names another Chromium |
| `npm run build` | Writes `dist/` for `/flightdeck/` |

## Add or change a page

1. Write the queries in `src/queries/<page>.sql`. Start each one with `-- name: <name>`.
2. Load them in `src/pages/<page>.astro`: `const { runs } = await loadQueries("<page>");`
3. Put the content in `<Base title="..." description="...">`. Use the parts below.
4. Link to another page with `url("/play")` from `src/lib/site.ts`.
5. Run `npm run check` and `npm test`.

Rules that `npm test` enforces:

| Rule | Reason |
|---|---|
| A number in the text comes from `Num`, `Stat`, `BigNumber` or `DataTable` | The test runs its query again and compares |
| A number that is not data is inside an element with `data-fixed` | For example `<span data-fixed>5</span> pages` |
| A query gives the same rows in DuckDB 2.0.1 and in the browser engine, DuckDB 1.4.3 | The reader can run it |
| The first view is under 500 KB compressed and asks for no DuckDB file | The page opens fast on a phone |
| A link, a section and an old address lead to something that exists | A reader keeps old links |
| The run button on Explore answers in Chrome, and asks no other host | The engine has parts that Node does not run |

Keep arithmetic in SQL. A page only shows a result.

## Parts

| Part | Use |
|---|---|
| `Base` | The frame: head, menu, footer, age of the data |
| `Band` | A section with its heading. `ground` is `plain`, `castle`, `lair` or `bastion` |
| `Num` | One value in a sentence: `<Num from={runs} column="kills" row={0} />` |
| `Stat` | One large value with a label |
| `BigNumber` | One whole number in the title lettering |
| `DataTable` | The rows of a query. `columns` picks, orders and names them. On a phone the first column stays in view |
| `Chart` | An Observable Plot drawing, with its numbers and its SQL |
| `Sql` | The SQL of a query, folded, with the run button |
| `Sections` | The links to the sections of a long page |
| `SqlBox` | The run button for your own element with `data-sql`, for example a `<textarea>` |
| `Sprite` | One drawing of the game, by its id in `src/assets/sprites.svg` |
| `Word` | A word in the title lettering. It has only the letters of FLIGHTDECK and the digits |

Classes in `src/styles/global.css`: `wrap`, `lede`, `dim`, `card`, `columns`, `refused`, `screen`, `go`, `go alt`, `sr`.

The colours are in `src/styles/tokens.css`. Trust and Tuning use the `plain` ground and few sprites.

`Num`, `Stat` and a `DataTable` column take `digits` and `unit`.

## Charts

`Chart` calls `draw(size)` three times, for `wide`, `middle` and `narrow`. It shows the one that fits.
`columns` gives each column of the numbers table a heading that a person can read.

- Give a colour as a token, for example `fill: "var(--crow)"`.
- Text is 14 pixels, so set `marginLeft` and `marginBottom` for the labels.
- Name the colours in `legend`. The Plot option `legend` does nothing here.
- `tip`, `crosshair` and `pointer` stop the build, because a chart is a still drawing. The `title` channel gives hover text.

## SQL in the browser

| File | Size | Compressed |
|---|---|---|
| `duckdb-eh.wasm` | 34.2 MB | 7.6 MB |
| `parquet.duckdb_extension.wasm` | 3.0 MB | 0.7 MB |
| The worker and the loader | 1.0 MB | 0.2 MB |

- All of them come from this site. The browser asks no other host.
- npm installs the engine and the build copies it. Git does not hold it.
- Git holds the Parquet extension, because no npm package has it. DuckDB checks its signature.
- The other extensions are absent. `current_date` and time zones need `icu`, so they fail in the browser.
- A page can name any relation in `warehouse/curated`. The browser downloads only those the SQL names.

A new `@duckdb/duckdb-wasm` needs a new Parquet extension. Its address is
`https://extensions.duckdb.org/<version>/wasm_eh/parquet.duckdb_extension.wasm`.
Put it under `public/duckdb-extensions/<version>/wasm_eh/`. `npm test` fails while the two differ.

## Origin of the pictures and type

| Item | Origin | Licence |
|---|---|---|
| `src/assets/sprites.svg`, `src/assets/tiles/*.png` | The drawing code of [Crow Archer](https://github.com/MrBisonte/crow-archer) | MIT, same author as this repository |
| `dark_archer`, `dark_knight` in `src/assets/sprites.svg` | Standing poses put together from the drawings of the archer, the knight and the two beaten bosses. The game has other ones | MIT |
| `src/lib/lettering.ts` | The title screen of Crow Archer. The digits follow the same style | MIT |
| Type | Fonts of the reader's system | No font file in the site |
| `parquet.duckdb_extension.wasm` | [DuckDB](https://github.com/duckdb/duckdb) 1.4.3 | MIT |
