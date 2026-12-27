"""Balance and crashes per game version."""
from helpers import FIRST_SRV, Recording

OLD, NEW = "0.1.0+5945a17", "0.2.0+0a1b2c3"


def play(cid: str, day: int, **hello) -> Recording:
    """Two seconds of play, two kills, a hit, a lost boss fight and an error."""
    recording = Recording(cid=cid, srv=FIRST_SRV + day * 86_400_000, **hello)
    recording.beat("CROW_KILLED", "PLAYER_HIT", state="boss_fight", boss="crowking", kills=1)
    recording.beat("CROW_KILLED", kills=2)
    recording.beat("GAME_OVER", state="gameover", t=3.0)
    recording.err()
    return recording


def test_each_build_has_a_row_in_order_of_arrival(warehouse_of):
    """The oldest recording has no build, and the row says so."""
    con = warehouse_of(play("page-old", 0), play("page-new", 2, build=NEW),
                       play("page-mid", 1, build=OLD), play("page-mid-2", 3, build=OLD))
    rows = con.execute("""
        SELECT build_seq, build, page_loads, runs, minutes_played, kill_events, kills_per_min,
               deaths, death_pct, boss_encounters, boss_died, boss_defeated_pct, errors, alarms
        FROM build_summary ORDER BY build_seq""").fetchall()
    assert rows == [
        (1, "before versions", 1, 1, 0.0, 2, 60.0, 1, 100.0, 1, 1, 0.0, 1, 0),
        (2, OLD, 2, 2, 0.1, 4, 60.0, 2, 100.0, 2, 2, 0.0, 2, 0),
        (3, NEW, 1, 1, 0.0, 2, 60.0, 1, 100.0, 1, 1, 0.0, 1, 0)]


def test_a_page_load_with_no_run_still_counts(warehouse_of):
    con = warehouse_of(Recording(build=NEW))
    assert con.execute("SELECT page_loads, runs, minutes_played, kills_per_min, death_pct, "
                       "boss_defeated_pct FROM build_summary").fetchall() == [(1, 0, 0.0, None, None, None)]


def test_a_page_load_that_never_said_hello_has_its_own_row(warehouse_of):
    silent = play("page-silent", 1)
    silent.records.pop(0)
    con = warehouse_of(play("page-old", 0), silent)
    assert con.execute("SELECT build, page_loads, runs FROM build_summary ORDER BY build_seq"
                       ).fetchall() == [("before versions", 1, 1), ("no hello record", 1, 1)]


def test_a_second_hello_does_not_count_a_page_load_twice(warehouse_of):
    """Anyone can post. sessions has one row per hello, so a join on it doubles."""
    recording = play("page-twice", 0, build=NEW)
    recording.records.append({**recording.records[0], "srv": recording.srv + 1})
    con = warehouse_of(recording)
    assert con.execute("SELECT build, page_loads, runs, errors FROM build_summary").fetchall() \
        == [(NEW, 1, 1, 1)]
    assert con.execute("SELECT runs, deaths FROM build_hero_balance WHERE build <> 'every build'"
                       ).fetchall() == [(1, 1)]


def test_the_alarms_split_by_class(warehouse_of):
    recording = Recording(build=NEW)
    recording.beat()
    for name in ("loop-dead", "loop-dead", "no-frames", "never-heard-of"):
        recording.alarm(name)
    assert warehouse_of(recording).execute(
        "SELECT alarms, loop_dead_alarms, logic_freeze_alarms, no_frames_alarms, "
        "page_loads_with_incident FROM build_summary").fetchall() == [(4, 2, 0, 1, 1)]


def test_balance_per_build_and_hero(warehouse_of):
    knight = play("page-knight", 1, build=NEW)
    for record in knight.records:
        if "pulse" in record:
            record["pulse"]["char"] = "knight"
    con = warehouse_of(play("page-old", 0), knight)
    rows = con.execute("""
        SELECT build_seq, build, character_key, runs, kill_events, kills_per_min, deaths,
               hits_taken, hits_taken_per_min, boss_encounters, boss_died, avg_run_sim_s
        FROM build_hero_balance WHERE runs > 0 ORDER BY build_seq, character_key""").fetchall()
    figures = (1, 2, 60.0, 1, 1, 30.0, 1, 1, 2.0)
    assert rows == [(0, "every build", "archer", *figures), (0, "every build", "knight", *figures),
                    (1, "before versions", "archer", *figures), (2, NEW, "knight", *figures)]
    assert con.execute("SELECT count(*) FROM build_hero_balance WHERE build = 'every build'"
                       ).fetchone() == (5,)


def test_equal_faults_of_one_build_are_one_row(warehouse_of):
    second = play("page-b", 1, build=NEW)
    second.err()
    second.alarm("loop-dead")
    con = warehouse_of(play("page-a", 0, build=NEW), second, play("page-c", 2, build=OLD))
    rows = con.execute("SELECT build, incident, what, location, times, page_loads "
                       "FROM build_incidents ORDER BY build_seq, incident, what").fetchall()
    assert rows == [(NEW, "alarm", "loop-dead", None, 1, 1), (NEW, "error", "Error: x", "a.ts:1:2", 3, 2),
                    (OLD, "error", "Error: x", "a.ts:1:2", 1, 1)]


def test_home_names_the_newest_version_and_counts_versions_only(warehouse_of):
    """The last page load is no version, and the one before it is an old page in a cache."""
    con = warehouse_of(play("page-old", 0, build=OLD), play("page-new", 1, build=NEW),
                       play("page-cached", 2, build=OLD), play("page-text", 3, build="see my site"))
    assert con.execute("SELECT builds, latest_build FROM home_facts").fetchone() == (2, NEW)


def test_the_authors_own_error_stays_in_the_records_and_has_a_mark(warehouse_of):
    recording = play("page-a", 0, build=NEW)
    recording.err()["msg"] = "Uncaught Error: flight-recorder self-test"
    con = warehouse_of(recording)
    assert con.execute("SELECT errors, self_tests FROM build_summary").fetchall() == [(2, 1)]
    assert con.execute("SELECT what, self_test FROM build_incidents ORDER BY what").fetchall() == [
        ("Error: x", False), ("Uncaught Error: flight-recorder self-test", True)]
