"""Three kinds of kill, one HUD counter, and what counts as a shot.

The HUD counts crows. The game keeps skeletons and soldiers in counters of their
own and sends neither, so the event ring is the only record of them.
"""
import pytest

from helpers import Recording


def mixed_run() -> Recording:
    """2 crows, 3 skeletons and 20 soldiers. The HUD reads 2."""
    recording = Recording()
    recording.beat("CROW_KILLED", "CROW_KILLED", "WEAPON_FIRED", kills=2)
    recording.beat(*["SKELETON_KILLED"] * 3, "ICE_BOLT_FIRED", map="castle")
    recording.beat(*["SOLDIER_KILLED"] * 20, "WEAPON_FIRED", "WEAPON_FIRED", map="cavern")
    recording.beat()
    return recording


KILLS = "kills, crow_kills, skeleton_kills, soldier_kills, kill_events"


def test_a_run_counts_each_kind_of_kill(warehouse_of):
    con = warehouse_of(mixed_run())
    assert con.execute(f"SELECT {KILLS} FROM fact_run").fetchall() == [(2, 2, 3, 20, 25)]


def test_every_kill_event_names_its_victim(warehouse_of):
    con = warehouse_of(mixed_run())
    rows = con.execute("SELECT message, victim, count(*) FROM run_kill_events "
                       "GROUP BY ALL ORDER BY victim").fetchall()
    assert rows == [("CROW_KILLED", "crow", 2), ("SKELETON_KILLED", "skeleton", 3),
                    ("SOLDIER_KILLED", "soldier", 20)]


def test_the_counter_agrees_with_the_crows_it_counts(warehouse_of):
    con = warehouse_of(mixed_run())
    assert con.execute("SELECT counter_kills, event_kills, events_minus_counter, agrees "
                       "FROM kill_reconciliation").fetchall() == [(2, 2, 0, True)]


def test_a_counter_that_misses_a_crow_still_disagrees(warehouse_of):
    recording = Recording()
    recording.beat("CROW_KILLED", "CROW_KILLED", kills=1)
    con = warehouse_of(recording)
    assert con.execute("SELECT events_minus_counter, agrees FROM kill_reconciliation"
                       ).fetchall() == [(1, False)]


def test_the_scorecard_ranks_every_kill(warehouse_of):
    """The soldier run has the lower counter and the higher total."""
    crows = Recording(cid="crows-only", srv=1_788_100_000_000)
    crows.beat(*["CROW_KILLED"] * 5, kills=5)
    crows.beat()
    con = warehouse_of(mixed_run(), crows)
    rows = con.execute(f"SELECT rank_by_kills, {KILLS}, kills_per_min FROM run_scorecard "
                       "ORDER BY rank_by_kills").fetchall()
    assert rows == [(1, 2, 2, 3, 20, 25, 500.0), (2, 5, 5, 0, 0, 5, 300.0)]


def test_combat_counts_the_players_shots_only(warehouse_of):
    """ICE_BOLT_FIRED is an ice skeleton firing at the player."""
    con = warehouse_of(mixed_run())
    assert con.execute("SELECT shots, kills, crow_kills, skeleton_kills, soldier_kills "
                       "FROM character_combat").fetchall() == [(3, 25, 2, 3, 20)]


def test_a_character_that_did_nothing_still_has_a_combat_row(warehouse_of):
    recording = Recording()
    recording.beat()
    recording.beat()
    con = warehouse_of(recording)
    assert con.execute("SELECT character_key, runs, shots, kills FROM character_combat"
                       ).fetchall() == [("archer", 1, 0, 0)]


def test_a_log_line_with_an_event_name_is_no_kill(warehouse_of):
    recording = Recording()
    recording.beat(recording.event("CROW_KILLED", source="window"))
    assert warehouse_of(recording).execute("SELECT kill_events FROM fact_run").fetchone() == (0,)


# --------------------------------------------------------------------------
# Two runs that follow each other closely
# --------------------------------------------------------------------------
def test_an_event_between_two_close_runs_counts_once(warehouse_of):
    """A restart takes about a second, inside the tolerance of both runs. The
    window alone gave the kill to each of them."""
    recording = Recording()
    recording.beat("CROW_KILLED", kills=1)
    recording.beat("CROW_KILLED", kills=2)
    recording.beat("CROW_KILLED", state="gameover")
    recording.beat(state="playing", kills=0)
    recording.beat("CROW_KILLED", kills=1)
    con = warehouse_of(recording)
    assert con.execute("SELECT kills, crow_kills FROM fact_run ORDER BY run_seq"
                       ).fetchall() == [(2, 3), (1, 1)]


# --------------------------------------------------------------------------
# A retry of the crow king
# --------------------------------------------------------------------------
def retry() -> Recording:
    """The game puts the counter back to the ten kills that called him."""
    recording = Recording()
    recording.beat(state="boss_entrance", boss="crowking", kills=10)
    recording.beat("CROW_KILLED", state="boss_fight", kills=11)
    recording.beat("CROW_KILLED", kills=12)
    recording.beat(state="gameover")
    return recording


def test_a_retry_counts_only_its_own_crows(warehouse_of):
    con = warehouse_of(retry())
    assert con.execute(f"SELECT {KILLS} FROM fact_run").fetchall() == [(2, 2, 0, 0, 2)]
    assert con.execute("SELECT counter_kills, event_kills, agrees FROM kill_reconciliation"
                       ).fetchall() == [(2, 2, True)]


def test_a_retry_does_not_open_with_a_kill(warehouse_of):
    con = warehouse_of(retry())
    assert con.execute("SELECT t_first_kill_s, max_kills_one_beat FROM run_scorecard"
                       ).fetchall() == [(1.0, 1)]


def test_a_kill_in_the_second_of_the_death_counts(warehouse_of):
    """The counter with that kill arrives on the gameover beat, after the run."""
    recording = Recording()
    recording.beat("CROW_KILLED", kills=1)
    recording.beat("CROW_KILLED", "CROW_KILLED", state="gameover", kills=3)
    con = warehouse_of(recording)
    assert con.execute("SELECT counter_kills, event_kills, agrees FROM kill_reconciliation"
                       ).fetchall() == [(3, 3, True)]


def test_a_counter_reset_after_the_run_takes_nothing_off(warehouse_of):
    recording = Recording()
    recording.beat("CROW_KILLED", kills=1)
    recording.beat(state="menu", kills=0)
    con = warehouse_of(recording)
    assert con.execute("SELECT kills FROM fact_run").fetchall() == [(1,)]


def test_a_first_fight_keeps_the_ten_kills_before_it(warehouse_of):
    recording = Recording()
    recording.beat(*["CROW_KILLED"] * 10, kills=10)
    recording.beat(state="boss_entrance", boss="crowking")
    recording.beat("CROW_KILLED", state="boss_fight", kills=11)
    con = warehouse_of(recording)
    assert con.execute("SELECT counter_kills, event_kills FROM kill_reconciliation"
                       ).fetchall() == [(11, 11)]


# --------------------------------------------------------------------------
# A page whose clock is wrong
# --------------------------------------------------------------------------
@pytest.mark.parametrize("skew_ms", [-86_400_000, -5_000, 0, 5_000, 86_400_000])
def test_a_wrong_page_clock_changes_no_count(warehouse_of, skew_ms):
    """A computer five seconds slow once lost every kill and its defeat."""
    recording = Recording()
    recording.beat(*["CROW_KILLED"] * 3, kills=3)
    recording.beat("CROW_KILLED", state="boss_fight", boss="crowking", kills=4)
    recording.beat("BOSS_DEATH_START")
    recording.beat(state="chooser", boss=None)
    for record in recording.records:
        record["wall"] += skew_ms
        for event in record.get("events", []):
            event["timestamp"] += skew_ms
    con = warehouse_of(recording)
    assert con.execute("SELECT kills, kill_events FROM fact_run").fetchall() == [(4, 4)]
    assert con.execute("SELECT outcome FROM fact_boss_encounter").fetchall() == [("defeated",)]


def test_the_scorecard_times_a_kill_in_the_second_of_the_death(warehouse_of):
    """The counter reaches 50 on the beat after the run, so the run reached it at its end."""
    recording = Recording()
    recording.beat(kills=40)
    recording.beat(kills=48)
    recording.beat("CROW_KILLED", "CROW_KILLED", "GAME_OVER", state="gameover", kills=50)
    con = warehouse_of(recording)
    assert con.execute("SELECT kills, t_50_kills_s = duration_s, rank_by_50_kills "
                       "FROM run_scorecard").fetchall() == [(50, True, 1)]


def test_an_event_with_no_time_is_in_no_run_and_no_stage(warehouse_of):
    recording = Recording()
    recording.beat("CROW_KILLED", recording.event("CROW_KILLED") | {"timestamp": None}, kills=2)
    recording.beat(kills=2)
    con = warehouse_of(recording)
    assert con.execute("SELECT (SELECT sum(kill_events) FROM fact_run), "
                       "(SELECT sum(kill_events) FROM fact_stage)").fetchone() == (1, 1)
