# ADR 0005. Build the site with Astro, and write the numbers into the pages

| Field | Value |
|---|---|
| Status | Accepted |
| Date | 2026-12-27 |
| Supersedes | The parts of ADR 0001 that name Observable Framework |
| Relates to | `web/README.md`, `.github/workflows/ci.yml` |

---

## 1. Context

The first site used Observable Framework. Each page loaded DuckDB and its Parquet
files in the browser, and drew its numbers there.

```
 before   page opens -> DuckDB 7.6 MB -> Parquet -> query -> number
 now      build runs the query -> number is in the HTML -> page opens
```

| Problem | Effect |
|---|---|
| A page showed no number until DuckDB ran | A phone waited for the engine before the first number |
| A Parquet read could fail in the browser | The page then showed an error in place of its charts |
| Framework fetched its libraries during a build | A network error stopped a deploy |
| Text beside a number was typed by hand | It went out of date when 31 more runs arrived |

## 2. Decision

| Part | Choice |
|---|---|
| Site tool | Astro 7.5.3, in `web/`. It writes plain HTML files |
| Numbers | The build runs each query with the DuckDB CLI and writes the result into the page |
| Charts | Observable Plot draws them as SVG during the build |
| The reader's SQL | DuckDB-WASM, from this site. It loads when the reader runs a query, and not before |
| Old addresses | One small file each, from `web/src/lib/moved.ts`, sends the reader on |

## 3. Consequences

### Accepted

- A page is complete with JavaScript off.
- The first view is under 500 KB compressed. `npm test` enforces it.
- A test runs each query again and compares the result with the number on the page.
- A query that fails stops the build, so the site that is live stays.

### Paid

- The build needs the DuckDB CLI beside Node.
- The browser engine is DuckDB 1.4.3 and the pipeline is 2.0.1. A test runs each
  published query on both.
- Git holds one binary, the Parquet extension of the browser engine, because no npm
  package has it.

### Trigger to revisit

- The first view of a page passes 500 KB, or a build passes ten minutes.

## 4. Alternatives rejected

| Option | Why not |
|---|---|
| Keep Observable Framework | It loads DuckDB on each page with a query, and gives little control over the layout |
| Plain HTML and a script | It needs its own code for shared parts, links and asset names, which Astro has |
| A server that answers queries | It needs a host and a plan for a hostile query. ADR 0001 has the reasons |
