"""One run, drawn from one relation: every beat and every marked moment on one
clock, the server's."""
import pytest

from helpers import Recording


def replayed() -> Recording:
    recording = Recording()
    recording.beat("CROW_KILLED", kills=1, hp=9)
    recording.beat(recording.event("CROW_KILLED", 400), state="boss_entrance", boss="crowking",
                   kills=2, hp=8)
    recording.beat("BOSS_DEATH_START", state="boss_fight")
    recording.beat(state="talents", boss=None)
    recording.beat(state="playing", map="castle", hp=7)
    recording.beat("SKELETON_KILLED", hp=1)
    recording.beat(recording.event("GAME_OVER", 700), state="gameover", hp=0)
    return recording


def moments(con) -> list[tuple]:
    return con.execute("SELECT t_s, moment, detail, state, map_key, boss_key, hp, kills_so_far "
                       "FROM run_replay WHERE row_kind = 'moment' ORDER BY run_id, seq").fetchall()


MOMENTS = [
    (0.0, "kill", "crow", "playing", "forest", None, 9, 1),
    (0.6, "kill", "crow", "playing", "forest", None, 9, 2),
    (1.0, "boss met", "crowking", "boss_entrance", "forest", "crowking", 8, 2),
    (1.5, "boss defeated", "crowking", "boss_entrance", "forest", "crowking", 8, 2),
    (4.0, "stage change", "castle", "playing", "castle", None, 7, 2),
    (4.5, "kill", "skeleton", "playing", "castle", None, 7, 3),
    (5.3, "death", None, "playing", "castle", None, 1, 3),
]


@pytest.mark.parametrize("skew_ms", [-86_400_000, -5_000, 0, 86_400_000])
def test_the_moments_of_a_run_in_order(warehouse_of, skew_ms):
    recording = replayed()
    for record in recording.records:
        record["wall"] += skew_ms
        for event in record.get("events", []):
            event["timestamp"] += skew_ms
    assert moments(warehouse_of(recording)) == MOMENTS


def test_the_beats_cover_the_run_without_a_hole(warehouse_of):
    con = warehouse_of(replayed())
    rows = con.execute("SELECT t_s, t_end_s, phase, hp, kills_so_far FROM run_replay "
                       "WHERE row_kind = 'beat' ORDER BY seq").fetchall()
    assert rows == [(0.0, 1.0, "play", 9, 1), (1.0, 2.0, "boss", 8, 2), (2.0, 3.0, "boss", 8, 2),
                    (3.0, 4.0, "pause", 8, 2), (4.0, 5.0, "play", 7, 2), (5.0, 6.0, "play", 1, 3)]


def test_the_last_row_holds_every_kill_of_the_run(warehouse_of):
    con = warehouse_of(replayed())
    assert con.execute("SELECT max(kills_so_far), arg_max(kills_so_far, seq), "
                       "(SELECT kill_events FROM fact_run) FROM run_replay").fetchone() == (3, 3, 3)


def test_a_run_with_no_event_and_no_death_still_replays(warehouse_of):
    recording = Recording()
    recording.beat()
    recording.beat()
    con = warehouse_of(recording)
    assert con.execute("SELECT seq, t_s, row_kind, moment, kills_so_far FROM run_replay ORDER BY seq"
                       ).fetchall() == [(1, 0.0, "beat", None, 0), (2, 1.0, "beat", None, 0)]


def test_a_death_without_its_event_is_marked_at_the_last_beat(warehouse_of):
    """The ring can lose the event. The game over screen still says he died."""
    recording = Recording()
    recording.beat()
    recording.beat()
    recording.beat(state="gameover")
    assert [row[:2] for row in moments(warehouse_of(recording))] == [(1.0, "death")]


def test_two_close_runs_keep_their_own_moments(warehouse_of):
    recording = Recording()
    recording.beat("CROW_KILLED", kills=1)
    recording.beat("GAME_OVER", state="gameover")
    recording.beat(state="playing", kills=0)
    recording.beat("CROW_KILLED", kills=1)
    con = warehouse_of(recording)
    assert con.execute("SELECT run_seq, t_s, moment, kills_so_far FROM run_replay "
                       "JOIN fact_run USING (run_id) WHERE moment IS NOT NULL ORDER BY run_seq, seq"
                       ).fetchall() == [(1, 0.0, "kill", 1), (1, 0.5, "death", 1), (2, 0.5, "kill", 1)]


def test_a_retry_opens_with_no_kill_and_meets_the_king_at_once(warehouse_of):
    recording = Recording()
    recording.beat(state="boss_entrance", boss="crowking", kills=10)
    recording.beat("CROW_KILLED", state="boss_fight", kills=11)
    recording.beat("GAME_OVER", state="gameover")
    con = warehouse_of(recording)
    assert [(row[0], row[1], row[7]) for row in moments(con)] \
        == [(0.0, "boss met", 0), (0.5, "kill", 1), (1.5, "death", 1)]


def test_a_boss_and_a_map_nobody_listed_are_marked_too(warehouse_of):
    recording = Recording()
    recording.beat()
    recording.beat(map="sky_temple", boss="bone_colossus", state="boss_fight")
    assert [(row[1], row[2]) for row in moments(warehouse_of(recording))] \
        == [("stage change", "sky_temple"), ("boss met", "bone_colossus")]
