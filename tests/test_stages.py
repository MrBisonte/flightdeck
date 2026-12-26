"""A stage is one stretch of a run on one map. fact_stage is that grain, and
stage_progress counts it per mode and map."""
import pytest

from helpers import Recording


def campaign() -> Recording:
    """Forest, crow king down, castle, and dead there."""
    recording = Recording()
    recording.beat("CROW_KILLED", kills=1)
    recording.beat("CROW_KILLED", state="boss_fight", boss="crowking", kills=2)
    recording.beat("BOSS_DEATH_START")
    recording.beat(state="stage_intro", boss=None, map="castle")
    recording.beat("SKELETON_KILLED", state="playing")
    recording.beat("SKELETON_KILLED")
    recording.beat("GAME_OVER", state="gameover")
    return recording


STAGE = ("stage_seq, map_key, duration_s, sim_active_s, crow_kills, skeleton_kills, kill_events, "
         "bosses_met, bosses_defeated, ended")


def stages(con) -> list[tuple]:
    return con.execute(f"SELECT {STAGE} FROM fact_stage ORDER BY started_srv").fetchall()


def test_each_map_of_a_run_is_a_stage(warehouse_of):
    assert stages(warehouse_of(campaign())) == [
        (1, "forest", 3.0, 2.0, 2, 0, 2, 1, 1, "moved on"),
        (2, "castle", 2.0, 2.0, 0, 2, 2, 0, 0, "died")]


def test_the_stages_of_a_run_sum_to_the_run(warehouse_of):
    con = warehouse_of(campaign())
    assert con.execute("""
        SELECT sum(s.duration_s) = any_value(f.duration_s),
               sum(s.sim_active_s) = any_value(f.sim_active_s),
               sum(s.kill_events) = any_value(f.kill_events)
        FROM fact_stage s JOIN fact_run f USING (run_id) GROUP BY run_id""").fetchall() \
        == [(True, True, True)]


def test_a_map_visited_twice_is_two_stages_and_one_run(warehouse_of):
    recording = Recording()
    for name in ("forest", "castle", "forest"):
        recording.beat(map=name)
        recording.beat()
    con = warehouse_of(recording)
    assert [row[:2] for row in stages(con)] == [(1, "forest"), (2, "castle"), (3, "forest")]
    assert con.execute("SELECT runs, runs_reached, reached_pct, stages, moved_on, unresolved "
                       "FROM stage_progress WHERE mode_key = 'every mode' AND map_key = 'forest'"
                       ).fetchall() == [(1, 1, 100.0, 2, 1, 1)]


def test_the_share_counts_the_runs_of_its_own_mode(warehouse_of):
    """The castle is a stage of a brawl and a choice in waves."""
    waves = Recording(cid="waves-0001", srv=1_788_100_000_000)
    waves.beat(mode="waves", map="castle")
    waves.beat()
    short = Recording(cid="short-0001", srv=1_788_200_000_000)
    short.beat()
    con = warehouse_of(campaign(), waves, short)
    assert con.execute("SELECT mode_key, runs, runs_reached, reached_pct FROM stage_progress "
                       "WHERE map_key = 'castle' ORDER BY mode_key").fetchall() == [
        ("brawl", 2, 1, 50.0), ("every mode", 3, 2, 66.7), ("waves", 1, 1, 100.0)]


def test_every_documented_map_has_a_row_and_so_has_an_unknown_one(warehouse_of):
    recording = Recording()
    recording.beat(map="sky_temple")
    con = warehouse_of(recording)
    rows = con.execute("SELECT map_key, in_contract, description IS NULL, runs_reached "
                       "FROM stage_progress WHERE mode_key = 'every mode' ORDER BY map_key").fetchall()
    assert rows == [("bastion", True, False, 0), ("castle", True, False, 0),
                    ("cavern", True, False, 0), ("forest", True, False, 0),
                    ("maze", True, False, 0), ("sky_temple", False, True, 1)]


def test_a_map_the_page_never_sent_is_said_so(warehouse_of):
    recording = Recording()
    recording.beat(map=None)
    con = warehouse_of(recording)
    assert con.execute("SELECT map_key, in_contract FROM stage_progress WHERE runs_reached > 0 "
                       "AND mode_key = 'brawl'").fetchall() == [("not recorded", False)]


def test_the_endings_sum_to_the_stages(warehouse_of):
    con = warehouse_of(campaign())
    assert con.execute("SELECT count(*) FROM stage_progress WHERE stages <> "
                       "moved_on + died + won + left_to_menu + unresolved").fetchone() == (0,)


def test_a_win_ends_the_stage_as_won(warehouse_of):
    recording = Recording()
    recording.beat(mode="waves", map="cavern")
    recording.beat(state="win")
    assert [row[-1] for row in stages(warehouse_of(recording))] == ["won"]


@pytest.mark.parametrize("skew_ms", [-86_400_000, 0, 86_400_000])
def test_a_wrong_page_clock_moves_no_kill_to_another_stage(warehouse_of, skew_ms):
    recording = campaign()
    for record in recording.records:
        record["wall"] += skew_ms
        for event in record.get("events", []):
            event["timestamp"] += skew_ms
    assert [row[6] for row in stages(warehouse_of(recording))] == [2, 2]
