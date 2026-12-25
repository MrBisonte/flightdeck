"""The gold layer rests on assumptions the fixtures happen to satisfy.

Each test below pins one of them. If a future capture breaks an assumption, the
metric built on it becomes quietly wrong, which is the failure mode that costs
most: a dashboard that still renders.

The assumptions:

  - The kill counter resets to zero at the start of every run, so max(kills) is
    that run's kills rather than a running total across the page load.
  - Character and mode hold still for a whole run. Map does not, which is why
    fact_run reports a span of maps and not one map.
  - run_seq is an INTEGER in Parquet. A window sum returns HUGEINT, and HUGEINT
    lands as DOUBLE, so a consumer would have to cast it back.
  - A boss is defeated only where the ring holds a BOSS_DEATH_START for that
    fight. The state that followed a fight never decides it.
  - The event ring reaches a run through a 1.5 s tolerance on the run's srv
    bounds, and each event goes to one run. So kill_events sums to the ring's
    own kill count and not more.
  - The HUD counter counts crows. It equals the CROW_KILLED events in every run,
    and the skeletons are what kill_events adds.
"""
import pathlib
import re

import duckdb
import pytest

ROOT = pathlib.Path(__file__).resolve().parents[1]
CURATED = ROOT / "warehouse" / "curated"

pytestmark = pytest.mark.skipif(
    not (CURATED / "fact_run.parquet").exists(),
    reason="gold Parquet is missing, run ./demo.sh build first",
)


@pytest.fixture(scope="module")
def con():
    c = duckdb.connect()
    for name in ("fact_run", "fact_boss_encounter", "game_summary",
                 "character_usage", "boss_encounters_by_kind", "run_outcomes",
                 "run_pulse", "run_scorecard", "run_kill_events", "kill_bursts",
                 "kill_streaks", "kill_reconciliation", "run_funnel",
                 "character_combat"):
        path = (CURATED / f"{name}.parquet").as_posix()
        c.execute(f"CREATE VIEW {name} AS SELECT * FROM read_parquet('{path}')")
    return c


def one(con, sql):
    return con.execute(sql).fetchone()


# --------------------------------------------------------------------------
# Grain
# --------------------------------------------------------------------------
def test_spans_is_unique_on_its_key():
    """One beat can drain two trace summaries. Without event_id in the key, the
    sections of the two land on the same row key and nothing tells them apart."""
    path = (ROOT / "warehouse" / "curated" / "spans.parquet").as_posix()
    rows, distinct = duckdb.connect().execute(f"""
        SELECT count(*),
               count(DISTINCT (session_id, page_load_seq, srv, origin, event_id, span))
        FROM read_parquet('{path}')
    """).fetchone()
    assert rows == distinct


def test_run_id_is_unique(con):
    rows, distinct = one(con, "SELECT count(*), count(DISTINCT run_id) FROM fact_run")
    assert rows == distinct


def test_encounter_id_is_unique(con):
    rows, distinct = one(
        con, "SELECT count(*), count(DISTINCT encounter_id) FROM fact_boss_encounter")
    assert rows == distinct


def test_a_run_is_finer_than_a_page_load(con):
    """The whole reason gold exists. If these were equal, it would not."""
    runs, page_loads = one(
        con, "SELECT count(*), count(DISTINCT (session_id, page_load_seq)) FROM fact_run")
    assert runs > page_loads


def test_every_encounter_belongs_to_a_run(con):
    orphans, = one(con, """
        SELECT count(*) FROM fact_boss_encounter e
        WHERE NOT EXISTS (SELECT 1 FROM fact_run r WHERE r.run_id = e.run_id)
    """)
    assert orphans == 0


# --------------------------------------------------------------------------
# Typing
# --------------------------------------------------------------------------
@pytest.mark.parametrize("column, expected", [
    ("run_seq", "INTEGER"),
    ("page_load_seq", "INTEGER"),
])
def test_sequence_columns_are_integers_in_parquet(con, column, expected):
    """A HUGEINT window sum lands as DOUBLE. This is trap 3, again."""
    path = (CURATED / "fact_run.parquet").as_posix()
    types = dict(con.execute(
        f"SELECT column_name, column_type FROM (DESCRIBE SELECT * FROM read_parquet('{path}'))"
    ).fetchall())
    assert types[column] == expected


# --------------------------------------------------------------------------
# The assumptions the metrics rest on
# --------------------------------------------------------------------------
def test_hp_and_kills_are_never_negative(con):
    bad, = one(con, "SELECT count(*) FROM fact_run WHERE kills < 0 OR hp_min < 0")
    assert bad == 0


def test_a_run_never_ends_before_it_starts(con):
    bad, = one(con, "SELECT count(*) FROM fact_run WHERE ended_srv < started_srv")
    assert bad == 0


def test_play_time_never_exceeds_wall_time(con):
    """sim_active_s counts only states where the clock advances."""
    bad, = one(con, """
        SELECT count(*) FROM fact_run
        WHERE sim_active_s > duration_s + 0.05
    """)
    assert bad == 0


def test_map_is_reported_as_a_span_not_a_single_value(con):
    """One fixture run walks three maps. A single map column would lie."""
    path = (CURATED / "fact_run.parquet").as_posix()
    columns = {r[0] for r in con.execute(
        f"SELECT column_name FROM (DESCRIBE SELECT * FROM read_parquet('{path}'))"
    ).fetchall()}
    assert {"maps_visited", "first_map", "last_map"} <= columns
    assert "map" not in columns
    multi, = one(con, "SELECT count(*) FROM fact_run WHERE maps_visited > 1")
    assert multi > 0, "no multi-map run left to prove the point"


# --------------------------------------------------------------------------
# The metric views must agree with the facts under them
# --------------------------------------------------------------------------
def test_game_summary_agrees_with_fact_run(con):
    summary = con.execute("SELECT runs, max_kills, min_kills FROM game_summary").fetchone()
    facts = one(con, "SELECT count(*), max(kills), min(kills) FROM fact_run")
    assert summary == facts


def test_run_outcomes_cover_every_run(con):
    total, = one(con, "SELECT sum(runs) FROM run_outcomes")
    runs, = one(con, "SELECT count(*) FROM fact_run")
    assert total == runs


def test_character_usage_lists_every_documented_character(con):
    """A LEFT JOIN from the dimension. A character nobody played still shows."""
    listed, played = one(con, """
        SELECT count(*), count(*) FILTER (WHERE runs > 0) FROM character_usage
    """)
    assert listed == 5, "characters.csv documents five"
    assert played < listed, "the unplayed character is the point of the view"


def test_boss_counts_add_up(con):
    bad, = one(con, """
        SELECT count(*) FROM boss_encounters_by_kind
        WHERE encounters <> defeated + died + unresolved
    """)
    assert bad == 0


# --------------------------------------------------------------------------
# Honesty
# --------------------------------------------------------------------------
def test_every_defeat_rests_on_an_event(con):
    """4 of the 9 fights, and the ring holds 4 death events."""
    rows = con.execute("""
        SELECT boss_key, count(*) FILTER (WHERE defeated), count(*)
        FROM fact_boss_encounter GROUP BY 1 ORDER BY 1
    """).fetchall()
    assert rows == [("crowking", 2, 6), ("dark_archer", 1, 1),
                    ("dark_knight", 1, 1), ("minotaur", 0, 1)]


def test_the_outcome_and_the_flag_say_the_same(con):
    rows = con.execute("SELECT DISTINCT outcome, defeated FROM fact_boss_encounter "
                       "ORDER BY outcome").fetchall()
    assert rows == [("defeated", True), ("died", False), ("unresolved", False)]


def test_the_reference_data_decides_what_a_run_is(con):
    """Run membership must come from app_states.csv, not a list in the SQL."""
    sql = (ROOT / "pipeline" / "22_gold.sql").read_text(encoding="utf-8")
    assert "dim_app_state" in sql
    states = (ROOT / "fixtures" / "reference" / "app_states.csv").read_text(encoding="utf-8")
    header = states.splitlines()[0].split(",")
    assert "in_run" in header and "is_run_state" in header
    # Every documented state carries a value for both flags.
    for line in states.splitlines()[1:]:
        if line.strip():
            assert line.split(",")[1] in ("true", "false")
            assert line.split(",")[2] in ("true", "false")


def test_contract_caps_are_type_two(con):
    """The only historised dimension. Every cap has exactly one current row."""
    path = (CURATED / "contract_cap_history.parquet").as_posix()
    con.execute(f"CREATE OR REPLACE VIEW cap_history AS SELECT * FROM read_parquet('{path}')")
    caps, current = one(con, """
        SELECT count(DISTINCT cap_key), count(*) FILTER (WHERE is_current) FROM cap_history
    """)
    assert caps == 5, "the contract declares five caps"
    assert current == caps, "each cap must have exactly one row in force"
    open_ended, = one(con,
        "SELECT count(*) FROM cap_history WHERE is_current AND valid_to IS NOT NULL")
    assert open_ended == 0, "a current row cannot already be closed"
    closed_open, = one(con,
        "SELECT count(*) FROM cap_history WHERE NOT is_current AND valid_to IS NULL")
    assert closed_open == 0, "a superseded row must carry a valid_to"


@pytest.mark.parametrize("fact, grain, key, dimension", [
    ("fact_run", "run_id", "character_key", "character"),
    ("fact_boss_encounter", "encounter_id", "boss_key", "boss"),
])
def test_every_fact_finds_the_version_in_force_when_it_started(con, fact, grain, key,
                                                                dimension):
    """The reference files declare when each version was valid, so a fact can
    join the version in force at its own timestamp. Exactly one, not none and
    not two. srv is epoch milliseconds."""
    path = (CURATED / "reference_history.parquet").as_posix()
    unresolved, = one(con, f"""
        WITH matched AS (
            SELECT f.{key}, count(h.version_seq) AS versions
            FROM {fact} f
            LEFT JOIN read_parquet('{path}') h
                   ON h.dimension = '{dimension}'
                  AND h.member_key = f.{key}
                  AND to_timestamp(f.started_srv / 1000) >= h.valid_from
                  AND to_timestamp(f.started_srv / 1000)
                      < coalesce(h.valid_to, 'infinity'::TIMESTAMPTZ)
            GROUP BY f.{grain}, f.{key}
        )
        SELECT count(*) FILTER (WHERE versions <> 1) FROM matched
    """)
    assert unresolved == 0


# --------------------------------------------------------------------------
# The event ring, and the bridge that places it inside a run
# --------------------------------------------------------------------------
def test_no_kill_lands_in_two_runs(con):
    """The bridge is a time window, so overlap is the failure it can have. The
    fixtures hold no two runs that close: tests/test_kills_and_shots.py builds
    them."""
    repeated, = one(con, """
        SELECT count(*) FROM (SELECT session_id, page_load_seq, ts, message
                              FROM run_kill_events JOIN (SELECT DISTINCT run_id, session_id,
                                                         page_load_seq FROM run_pulse) USING (run_id)
                              GROUP BY ALL HAVING count(DISTINCT run_id) > 1)
    """)
    assert repeated == 0


def test_kill_events_sum_to_the_rings_own_count(con):
    """466 kill events in the fixtures. The bridge must lose none and invent none."""
    total, = one(con, "SELECT sum(kill_events) FROM fact_run")
    assert total == 466
    bridged, = one(con, "SELECT count(*) FROM run_kill_events")
    assert bridged == 466


def test_kill_events_is_an_integer_in_parquet(con):
    path = (CURATED / "fact_run.parquet").as_posix()
    types = dict(con.execute(
        f"SELECT column_name, column_type FROM (DESCRIBE SELECT * FROM read_parquet('{path}'))"
    ).fetchall())
    assert types["kill_events"] == "INTEGER"


def test_the_counter_stays_published_beside_the_events(con):
    """The rule is that both claims ship, so a reader can compare them."""
    path = (CURATED / "fact_run.parquet").as_posix()
    columns = {r[0] for r in con.execute(
        f"SELECT column_name FROM (DESCRIBE SELECT * FROM read_parquet('{path}'))"
    ).fetchall()}
    assert {"kills", "kill_events"} <= columns


# --------------------------------------------------------------------------
# The HUD counter is right, and it counts crows
# --------------------------------------------------------------------------
def test_the_counter_agrees_with_the_crow_events_in_every_run(con):
    disagree, = one(con, "SELECT count(*) FROM kill_reconciliation WHERE NOT agrees")
    assert disagree == 0


def test_the_skeletons_are_the_whole_difference(con):
    """36 and 7. The two runs that reached the castle killed skeletons there."""
    rows = con.execute("""
        SELECT maps_visited, kill_events - kills, skeleton_kills, soldier_kills
        FROM fact_run WHERE kill_events <> kills ORDER BY skeleton_kills
    """).fetchall()
    assert rows == [(2, 7, 7, 0), (3, 36, 36, 0)]


def test_the_three_kinds_sum_to_the_kill_events(con):
    for relation in ("fact_run", "run_scorecard"):
        bad, = one(con, f"SELECT count(*) FROM {relation} "
                        "WHERE crow_kills + skeleton_kills + soldier_kills <> kill_events")
        assert bad == 0, relation


def test_reconciliation_covers_every_run(con):
    rows, runs = one(con, """
        SELECT (SELECT count(*) FROM kill_reconciliation), (SELECT count(*) FROM fact_run)
    """)
    assert rows == runs


# --------------------------------------------------------------------------
# Bursts and streaks: one window, one parameter
# --------------------------------------------------------------------------
def test_the_biggest_burst_is_one_cast(con):
    """23 kills in 9 ms. A single hit, which is the number the page leads on."""
    row = one(con, """
        SELECT kills, span_ms, character_key FROM kill_bursts
        ORDER BY kills DESC, span_ms LIMIT 1
    """)
    assert row == (23, 9, "wizard")


def test_a_burst_chains_and_so_can_outrun_its_own_gap(con):
    """Each consecutive gap is at most 50 ms. The span of the chain is not capped.

    One burst in the fixtures spans 51 ms for that reason. The distinction
    matters because a reader who takes span_ms as the definition would call it
    a bug.
    """
    over, = one(con, "SELECT count(*) FROM kill_bursts WHERE span_ms > 50")
    assert over == 1


def test_every_kill_event_belongs_to_exactly_one_group(con):
    for view in ("kill_bursts", "kill_streaks"):
        grouped, = one(con, f"SELECT sum(kills) FROM {view}")
        assert grouped == 466, f"{view} lost or duplicated a kill"


def test_a_streak_is_never_finer_than_a_burst(con):
    """Same window, wider gap. So streaks group at least as much as bursts."""
    bursts, streaks = one(con, """
        SELECT (SELECT count(*) FROM kill_bursts), (SELECT count(*) FROM kill_streaks)
    """)
    assert streaks <= bursts


# --------------------------------------------------------------------------
# The funnel and the combat profile
# --------------------------------------------------------------------------
def test_the_funnel_is_the_known_shape(con):
    rows = con.execute("SELECT runs FROM run_funnel ORDER BY step_seq").fetchall()
    assert [r[0] for r in rows] == [8, 6, 6, 2, 2, 0]


def test_the_funnel_never_claims_a_win(con):
    """win is a documented state nobody reached. The zero is the point."""
    won, = one(con, "SELECT runs FROM run_funnel WHERE step = 'won'")
    assert won == 0


def test_the_funnel_starts_from_every_run(con):
    first, runs = one(con, """
        SELECT (SELECT runs FROM run_funnel WHERE step_seq = 1),
               (SELECT count(*) FROM fact_run)
    """)
    assert first == runs


def test_character_combat_counts_every_kind_of_kill(con):
    """The HUD counters sum to less, because they leave the skeletons out."""
    combat, crows, counter = one(con, """
        SELECT (SELECT sum(kills) FROM character_combat),
               (SELECT sum(crow_kills) FROM character_combat),
               (SELECT sum(kills) FROM fact_run)
    """)
    assert combat == 466
    assert crows == counter == 423


def test_shots_are_the_players_own(con):
    """The wizard once read 200. 62 of those were ice skeletons firing back."""
    rows = con.execute("SELECT character_key, shots FROM character_combat").fetchall()
    assert dict(rows) == {"archer": 259, "ranger": 87, "wizard": 138}


def test_character_combat_covers_every_played_character(con):
    profiled, played = one(con, """
        SELECT (SELECT count(*) FROM character_combat),
               (SELECT count(DISTINCT character_key) FROM fact_run)
    """)
    assert profiled == played


def test_the_wizard_has_no_miss_event(con):
    """A cast cannot miss in the wire format, so kills per shot is not comparable
    across characters without saying so. The page says so."""
    misses, = one(con, "SELECT misses FROM character_combat WHERE character_key = 'wizard'")
    assert misses == 0


# --------------------------------------------------------------------------
# The leaderboard ranks every kill
# --------------------------------------------------------------------------
def test_the_scorecard_ranks_on_every_kill(con):
    top = one(con, """
        SELECT kills, kill_events FROM run_scorecard ORDER BY rank_by_kills LIMIT 1
    """)
    assert top == (98, 105)
    inverted, = one(con, """
        SELECT count(*) FROM run_scorecard a JOIN run_scorecard b
          ON a.rank_by_kills < b.rank_by_kills AND a.kill_events < b.kill_events
    """)
    assert inverted == 0


def test_the_scorecard_covers_every_run(con):
    rows, runs = one(con, """
        SELECT (SELECT count(*) FROM run_scorecard), (SELECT count(*) FROM fact_run)
    """)
    assert rows == runs


# --------------------------------------------------------------------------
# The contract on the committed fixtures
# --------------------------------------------------------------------------
def published(con, name):
    return f"read_parquet('{(CURATED / f'{name}.parquet').as_posix()}')"


def test_the_fixtures_carry_no_unknown_value(con):
    """Every value in them is documented. A row here means the contract fell
    behind the game."""
    assert con.execute(f"FROM {published(con, 'unknown_values')}").fetchall() == []


def test_the_published_counts_add_up_without_a_filter(con):
    """clean + quarantine = landed, from the files a reader can download."""
    landed, clean, flagged = one(con, "SELECT landed_records, clean_records, flagged_records "
                                      f"FROM {published(con, 'contract_reconciliation')}")
    held, = one(con, f"SELECT count(*) FROM {published(con, 'quarantine')}")
    assert (landed, clean, held, flagged) == (1546, 1545, 1, 0)


# --------------------------------------------------------------------------
# What the pages read, against a count made from the raw lines without the SQL
# --------------------------------------------------------------------------
PAGE_RELATIONS = ("home_facts", "refused_by_reason", "fact_stage", "stage_progress", "hero_actions",
                  "run_replay", "kill_group_summary", "kill_group_sizes", "build_summary",
                  "build_hero_balance", "build_incidents")
DECIMAL = re.compile(r"(_s|_pct|_per_min|minutes_played|avg_kills)$")


@pytest.mark.parametrize("name", PAGE_RELATIONS)
def test_only_a_measure_with_a_unit_is_a_decimal(con, name):
    """Every count is an INTEGER in the file, so no page has to cast one."""
    types = dict(con.execute(f"SELECT column_name, column_type FROM (DESCRIBE FROM {published(con, name)})"
                             ).fetchall())
    assert {column for column, kind in types.items() if kind == "DOUBLE"} \
        == {column for column in types if DECIMAL.search(column)}
    assert set(types.values()) <= {"VARCHAR", "INTEGER", "BIGINT", "DOUBLE", "BOOLEAN"}


@pytest.mark.parametrize("sql, expected", [
    ("SELECT runs, deaths, kill_events, minutes_played, page_loads, boss_encounters, unexplained_gaps "
     "FROM {home_facts}", [(8, 5, 466, 18.0, 17, 9, 1)]),
    ("SELECT map_key, runs_reached, kill_events, sim_active_s FROM {stage_progress} "
     "WHERE mode_key = 'every mode' AND runs_reached > 0 ORDER BY runs_reached DESC, map_key",
     [("forest", 8, 423, 881.9), ("castle", 2, 43, 198.2), ("maze", 1, 0, 2.0)]),
    ("SELECT character_key, runs, kill_events, hits_taken, kills_per_min FROM {build_hero_balance} "
     "WHERE build = 'every build' AND runs > 0 ORDER BY character_key",
     [("archer", 3, 149, 17, 26.5), ("ranger", 2, 141, 12, 20.3), ("wizard", 3, 176, 13, 32.1)]),
    ("SELECT character_key, action_key, uses FROM {hero_actions} "
     "WHERE source_event LIKE 'WEAPON_FIRED%' AND uses > 0 ORDER BY uses DESC",
     [("archer", "arrow", 237), ("wizard", "bolt", 126), ("ranger", "crossbow", 87),
      ("archer", "pitchfork", 22), ("wizard", "broom", 12)]),
    ("SELECT build, page_loads, runs, errors, alarms FROM {build_summary}",
     [("before versions", 17, 8, 2, 4)]),
    ("SELECT moment, count(*) FROM {run_replay} WHERE moment IS NOT NULL GROUP BY 1 ORDER BY 1",
     [("boss defeated", 4), ("boss met", 9), ("death", 5), ("kill", 466), ("stage change", 3)]),
])
def test_the_page_numbers_on_the_fixtures(con, sql, expected):
    files = {name: published(con, name) for name in PAGE_RELATIONS}
    assert con.execute(sql.format(**files)).fetchall() == expected
