# Roadmap

Work that nobody has built or decided yet. A built feature lives in the README
and `docs/`, not here.

## Experiments

These features run today, but nothing depends on them yet. Each one carries a
comment that names this section. On the decision date, keep it, finish it, or
cut it.

| Experiment | Kind | Where | Decide by |
|---|---|---|---|
| Type 2 reference dimensions | Lab | `pipeline/21_gold_dimensions.sql`, ADR 0002 to 0004 | 2027-01-31 |
| PostgreSQL fallback target | Lab | `pipeline/30_load_postgres.py` | 2027-01-31 |
| `session_context` | Prep | `pipeline/20_curated.sql` | 2027-01-31 |

A lab feature tests an idea. A prep feature waits for a consumer that does not
exist yet.

## Cleanup

### Urgent

Nothing open.

### When there is time

- `scripts/sanitize_flightlog.py` reads `origins.csv` twice. Two of its
  functions only pass through to `keep_only`, and it prints problems in two
  places.

### Nice to have

- Keep one glossary and one topology diagram. `docs/hlad.md` and
  `docs/architecture.md` each carry both.
- Read `docs/hlad.md`, `docs/architecture.md` and `docs/defect-log.md` line by
  line for the same cleanup.
