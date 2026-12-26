"""Play time is what the game's own clock says, not how long the server waited.

The game stops its clock when a tab goes to the background, and the state on the
beat stays `playing`. So the time between two arrivals can be minutes while the
player played for none of it.
"""
from __future__ import annotations

from helpers import Recording


def played(con) -> list[tuple]:
    return con.execute("SELECT duration_s, sim_active_s FROM fact_run ORDER BY run_id").fetchall()


def test_a_background_tab_adds_no_play_time(warehouse_of):
    recording = Recording()
    recording.beat()
    recording.beat()
    recording.srv += 59_000
    recording.beat(t=2.0)          # a minute later, and the game clock stood still
    recording.beat(t=3.0)
    assert played(warehouse_of(recording)) == [(62.0, 2.0)]


def test_the_last_beat_counts_up_to_the_death(warehouse_of):
    recording = Recording()
    recording.beat()
    recording.beat()
    recording.beat("GAME_OVER", state="gameover", t=2.5)
    assert played(warehouse_of(recording)) == [(1.0, 1.5)]


def test_a_new_run_starts_its_own_clock(warehouse_of):
    """The clock goes back to zero, and a step back is never play time."""
    recording = Recording()
    recording.beat(t=40.0)
    recording.beat(t=41.0)
    recording.beat(state="charselect", t=0.0)
    recording.beat(state="playing", t=0.0)
    recording.beat(t=1.0)
    assert played(warehouse_of(recording)) == [(1.0, 1.0), (1.0, 1.0)]


def test_a_clock_that_leaps_adds_no_more_than_the_wall_time_allows(warehouse_of):
    recording = Recording()
    recording.beat(t=1.0)
    recording.beat(t=5000.0)
    # A second of tolerance, because a beat can arrive a little early or late.
    assert played(warehouse_of(recording)) == [(1.0, 2.0)]


def test_a_beat_without_a_clock_falls_back_to_its_state(warehouse_of):
    recording = Recording()
    recording.beat(t=None)
    recording.beat(t=None)
    recording.beat(state="paused", t=None)
    recording.beat(t=None)
    assert played(warehouse_of(recording)) == [(3.0, 2.0)]


def test_a_boss_fight_and_a_stage_use_the_same_clock(warehouse_of):
    recording = Recording()
    recording.beat(state="boss_fight", boss="crowking")
    recording.srv += 30_000
    recording.beat(t=1.0)
    recording.beat(t=2.0)
    con = warehouse_of(recording)
    assert con.execute("SELECT sim_active_s FROM fact_boss_encounter").fetchall() == [(1.0,)]
    assert con.execute("SELECT sim_active_s FROM fact_stage").fetchall() == [(1.0,)]
