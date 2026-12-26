"""The totals a page once added up itself."""
import pytest

from helpers import FIRST_SRV, Recording


def scored() -> list[Recording]:
    """A burst of three and a single kill, then a run of one kill that is longer."""
    first = Recording(cid="page-first")
    first.beat(*[first.event("CROW_KILLED", 500)] * 3, kills=3)
    first.beat("SKELETON_KILLED", state="boss_fight", boss="crowking")
    first.beat("GAME_OVER", state="gameover")
    second = Recording(cid="page-second", srv=FIRST_SRV + 86_400_000)
    second.beat("CROW_KILLED", kills=1, char="wizard")
    for _ in range(4):
        second.beat()
    return [first, second]


def test_groups_and_their_shares(warehouse_of):
    con = warehouse_of(*scored())
    columns = ("groups, multi_groups, kills, multi_kills, multi_kills_pct, avg_kills, biggest, "
               "biggest_span_ms, biggest_by")
    rows = con.execute(f"SELECT group_kind, gap_ms, character_key, {columns} FROM kill_group_summary "
                       "ORDER BY group_kind, character_key").fetchall()
    assert rows == [
        ("burst", 50, "archer", 2, 1, 4, 3, 75.0, 2.0, 3, 0, "archer"),
        ("burst", 50, "every hero", 3, 1, 5, 3, 60.0, 1.67, 3, 0, "archer"),
        ("burst", 50, "wizard", 1, 0, 1, 0, 0.0, 1.0, 1, 0, "wizard"),
        ("streak", 1000, "archer", 1, 1, 4, 4, 100.0, 4.0, 4, 1000, "archer"),
        ("streak", 1000, "every hero", 2, 1, 5, 4, 80.0, 2.5, 4, 1000, "archer"),
        ("streak", 1000, "wizard", 1, 0, 1, 0, 0.0, 1.0, 1, 0, "wizard")]


def test_the_sizes_hold_every_kill(warehouse_of):
    con = warehouse_of(*scored())
    assert con.execute("SELECT kills_in_group, groups, kills, kills_pct FROM kill_group_sizes "
                       "WHERE group_kind = 'burst' ORDER BY 1").fetchall() == [(1, 2, 2, 40.0), (3, 1, 3, 60.0)]


def test_a_recording_with_no_kill_has_a_group_row_that_says_so(warehouse_of):
    con = warehouse_of(Recording())
    assert con.execute("SELECT group_kind, character_key, groups, kills, multi_kills_pct, biggest "
                       "FROM kill_group_summary ORDER BY 1").fetchall() \
        == [("burst", "every hero", 0, 0, None, None), ("streak", "every hero", 0, 0, None, None)]


def test_the_scorecard_ranks_each_record_once(warehouse_of):
    """The page picks rank 1, so a tie must not give two runs."""
    con = warehouse_of(*scored())
    rows = con.execute("SELECT character_key, rank_by_kills_per_min, rank_by_duration, rank_by_50_kills "
                       "FROM run_scorecard ORDER BY started_srv").fetchall()
    assert rows == [("archer", 1, 2, None), ("wizard", 2, 1, None)]


def test_ties_break_by_the_earlier_run(warehouse_of):
    twins = [Recording(cid=f"page-twin-{n}", srv=FIRST_SRV + n * 86_400_000) for n in range(3)]
    for twin in twins:
        twin.beat(kills=60)
        twin.beat()
    con = warehouse_of(*reversed(twins))
    assert con.execute("SELECT rank_by_50_kills, rank_by_kills_per_min, rank_by_duration "
                       "FROM run_scorecard ORDER BY started_srv").fetchall() \
        == [(1, 1, 1), (2, 2, 2), (3, 3, 3)]


def test_the_scorecard_names_the_run(warehouse_of):
    recording = Recording(build="0.1.0+5945a17")
    recording.beat()
    recording.beat(map="castle")
    con = warehouse_of(recording)
    assert con.execute("SELECT mode_key, first_map, last_map, build, started_srv FROM run_scorecard"
                       ).fetchall() == [("brawl", "forest", "castle", "0.1.0+5945a17", FIRST_SRV + 1000)]


def test_the_funnel_carries_its_share(warehouse_of):
    con = warehouse_of(*scored())
    assert con.execute("SELECT runs, runs_pct FROM run_funnel ORDER BY step_seq").fetchall() \
        == [(2, 100.0), (1, 50.0), (0, 0.0), (0, 0.0), (0, 0.0)]


def funnel(con) -> dict[str, int]:
    return dict(con.execute("SELECT step, runs FROM run_funnel").fetchall())


def test_the_funnel_counts_a_win(warehouse_of):
    """The win screen comes after the run, so no beat of the run holds it."""
    recording = Recording()
    recording.beat(state="boss_fight", boss="crowking")
    recording.beat(state="win", boss=None)
    assert funnel(warehouse_of(recording))["won"] == 1


def test_the_funnel_and_the_fights_count_the_same_runs(warehouse_of):
    """A siege boss walks in during play, and a pause can end a fight at its entrance."""
    siege = Recording(cid="page-siege")
    siege.beat(mode="siege", boss="crowking")
    siege.beat()
    paused = Recording(cid="page-paused", srv=FIRST_SRV + 86_400_000)
    paused.beat(state="boss_entrance", boss="crowking")
    paused.beat(state="paused")
    con = warehouse_of(siege, paused)
    assert funnel(con)["met a boss"] == 2
    assert con.execute("SELECT count(DISTINCT run_id) FROM fact_boss_encounter").fetchall() == [(2,)]


def test_a_second_stage_is_a_second_map(warehouse_of):
    """The screen between two stages lasts under a second, so a beat can miss it."""
    recording = Recording()
    recording.beat()
    recording.beat(map="castle")
    assert funnel(warehouse_of(recording))["entered a second stage"] == 1


@pytest.mark.parametrize("screen", ["menu", "charselect", "mapselect"])
def test_a_run_that_ends_on_a_menu_screen_was_left(warehouse_of, screen):
    recording = Recording()
    recording.beat()
    recording.beat(state="paused")
    recording.beat(state=screen)
    assert warehouse_of(recording).execute("SELECT outcome FROM fact_run").fetchall() \
        == [("left to menu",)]


def test_the_controls_screen_belongs_to_the_run_it_opened_from(warehouse_of):
    """The pause menu opens it, and it goes back to the pause menu."""
    recording = Recording()
    recording.beat(state="menu")
    recording.beat(state="controls")
    recording.beat(state="menu")
    recording.beat(state="playing", kills=0)
    recording.beat("CROW_KILLED", kills=1)
    for screen in ("paused", "controls", "paused", "playing"):
        recording.beat(state=screen)
    recording.beat(state="gameover")
    assert warehouse_of(recording).execute("SELECT kills, duration_s, outcome FROM fact_run").fetchall() \
        == [(1, 5.0, "died")]


def test_a_log_that_stops_on_the_controls_of_a_run_has_no_ending(warehouse_of):
    recording = Recording()
    recording.beat()
    recording.beat(state="paused")
    recording.beat(state="controls")
    assert warehouse_of(recording).execute("SELECT outcome FROM fact_run").fetchall() \
        == [("unresolved, page load ended first",)]


def test_a_fight_carries_its_share_of_the_run(warehouse_of):
    recording = Recording()
    recording.beat(kills=10)
    recording.beat(state="boss_fight", boss="crowking")
    recording.beat("BOSS_DEATH_START", kills=40)
    con = warehouse_of(recording)
    assert con.execute("SELECT kills_during, run_kills, run_kills_pct, defeated_srv - started_srv "
                       "FROM fact_boss_encounter").fetchall() == [(30, 40, 75.0, 500)]


def test_a_fight_in_a_run_with_no_crow_has_no_share(warehouse_of):
    recording = Recording()
    recording.beat(state="boss_fight", boss="commander")
    con = warehouse_of(recording)
    assert con.execute("SELECT run_kills_pct, defeated_srv FROM fact_boss_encounter").fetchall() \
        == [(None, None)]


@pytest.mark.parametrize("hero, share", [("archer", 50.0), ("ranger", 50.0), ("wizard", None)])
def test_only_a_hero_with_a_miss_event_has_a_miss_rate(warehouse_of, hero, share):
    recording = Recording()
    recording.beat("WEAPON_FIRED", "WEAPON_FIRED", *["ARROW_MISS"] * (hero != "wizard"), char=hero)
    con = warehouse_of(recording)
    assert con.execute("SELECT misses_per_100_shots FROM character_combat").fetchall() == [(share,)]


def test_an_archer_who_never_missed_reads_zero(warehouse_of):
    recording = Recording()
    recording.beat("WEAPON_FIRED")
    assert warehouse_of(recording).execute(
        "SELECT misses_per_100_shots FROM character_combat").fetchall() == [(0.0,)]


def test_the_game_in_one_row(warehouse_of):
    con = warehouse_of(*scored())
    assert con.execute("SELECT runs, kill_events, deaths, boss_encounters, boss_defeated, boss_died, "
                       "boss_unresolved, runs_counter_agrees FROM game_summary").fetchall() \
        == [(2, 5, 1, 1, 0, 1, 0, 2)]


def test_each_refusal_reason_has_its_count(warehouse_of):
    recording = Recording()
    broken = {"kind": "beat", "cid": recording.cid, "srv": recording.srv + 1, "wall": 1}
    recording.records += [broken, {**broken, "srv": recording.srv + 2}]
    con = warehouse_of(recording)
    assert con.execute("SELECT reason, relation, records, landed_pct, last_srv - first_srv "
                       "FROM refused_by_reason").fetchall() \
        == [("required_field_missing", "landed", 2, 66.667, 1)]
