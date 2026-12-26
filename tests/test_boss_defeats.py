"""How a boss fight ends, from the event the game emits when a boss falls."""
import pytest

from helpers import Recording


def fights(con) -> list[tuple]:
    return con.execute("SELECT boss_key, defeated, outcome FROM fact_boss_encounter "
                       "ORDER BY started_srv").fetchall()


def fight(recording: Recording, boss: str, last_event: str | None = None) -> None:
    """An entrance, two beats of fighting and, after a defeat, a reward screen."""
    recording.beat(state="boss_entrance", boss=boss)
    recording.beat("BOSS_HIT", state="boss_fight")
    recording.beat(*[last_event] if last_event else [])


def test_a_death_event_inside_the_fight_is_a_defeat(warehouse_of):
    recording = Recording()
    fight(recording, "commander", "BOSS_DEATH_START")
    recording.beat(state="chooser", boss=None)
    assert fights(warehouse_of(recording)) == [("commander", True, "defeated")]


def test_the_game_over_screen_without_one_is_a_death(warehouse_of):
    recording = Recording()
    fight(recording, "commander")
    recording.beat(state="gameover")
    assert fights(warehouse_of(recording)) == [("commander", False, "died")]


def test_neither_is_unresolved(warehouse_of):
    """A reward screen is no longer read as a win. Only the event says defeat."""
    recording = Recording()
    fight(recording, "crowking")
    recording.beat(state="talents", boss=None)
    assert fights(warehouse_of(recording)) == [("crowking", False, "unresolved")]


def test_a_defeat_stands_when_the_player_dies_right_after(warehouse_of):
    recording = Recording()
    fight(recording, "crowking", "BOSS_DEATH_START")
    recording.beat(state="gameover")
    assert fights(warehouse_of(recording)) == [("crowking", True, "defeated")]


@pytest.mark.parametrize("before_ms", [990, 500, 10])
def test_two_close_fights_never_share_a_death(warehouse_of, before_ms):
    """The dark archer falls and the dark knight enters a second later, inside
    the tolerance of both fights. The first one ended, so the event is his."""
    recording = Recording()
    fight(recording, "dark_archer")
    recording.beat(recording.event("BOSS_DEATH_START", before_ms), state="boss_entrance",
                   boss="dark_knight")
    recording.beat(state="boss_fight")
    recording.beat()
    recording.beat()
    recording.beat(state="gameover")
    assert fights(warehouse_of(recording)) == [("dark_archer", True, "defeated"),
                                               ("dark_knight", False, "died")]


def test_two_defeats_in_a_row_are_two_defeats(warehouse_of):
    recording = Recording()
    fight(recording, "dark_archer", "BOSS_DEATH_START")
    fight(recording, "dark_knight", "BOSS_DEATH_START")
    recording.beat(state="chooser", boss=None)
    assert fights(warehouse_of(recording)) == [("dark_archer", True, "defeated"),
                                               ("dark_knight", True, "defeated")]


def test_the_same_boss_twice_in_a_siege_is_two_fights(warehouse_of):
    """A siege sends a boss in a wave and can send him again later. Beats with no
    boss on the field sit between the two."""
    recording = Recording()
    fight(recording, "crowking", "BOSS_DEATH_START")
    recording.beat(state="playing", boss=None, mode="siege")
    recording.beat()
    fight(recording, "crowking")
    recording.beat(state="gameover")
    assert fights(warehouse_of(recording)) == [("crowking", True, "defeated"),
                                               ("crowking", False, "died")]


def test_a_boss_outside_the_contract_gets_a_row(warehouse_of):
    recording = Recording()
    fight(recording, "necromancer", "BOSS_DEATH_START")
    recording.beat(state="chooser", boss=None)
    con = warehouse_of(recording)
    rows = con.execute("SELECT * EXCLUDE (sim_active_s) FROM boss_encounters_by_kind "
                       "WHERE boss_key IN ('necromancer', 'commander') ORDER BY 1").fetchall()
    assert rows == [("commander", "cavern boss", True, 0, 0, 0, 0),
                    ("necromancer", None, False, 1, 1, 0, 0)]
    assert con.execute("SELECT field, value FROM unknown_values").fetchall() \
        == [("boss", "necromancer")]


def test_the_boss_table_has_the_agreed_columns(warehouse_of):
    con = warehouse_of(Recording())
    cur = con.execute("SELECT * FROM boss_encounters_by_kind")
    assert [c[0] for c in cur.description] == [
        "boss_key", "description", "in_contract", "encounters", "defeated", "died",
        "unresolved", "sim_active_s"]


def test_a_boss_that_hunts_during_play_is_a_fight(warehouse_of):
    """The minotaur and the bosses of a siege are on the map in ordinary play. No
    entrance opens the fight and the state never changes to boss_fight."""
    recording = Recording()
    recording.beat(mode="siege")
    recording.beat(boss="crowking")
    recording.beat()
    recording.beat("BOSS_DEATH_START")
    recording.beat(boss=None)
    assert fights(warehouse_of(recording)) == [("crowking", True, "defeated")]


def test_a_fight_starts_when_the_boss_is_on_the_map(warehouse_of):
    """The game names the minotaur from the talent screen before his maze."""
    recording = Recording()
    recording.beat()
    for screen in ("chooser", "talents", "stage_intro"):
        recording.beat(state=screen, boss="minotaur")
    on_the_map = recording.beat(state="playing", map="maze")
    recording.beat()
    recording.beat(state="gameover")
    con = warehouse_of(recording)
    assert con.execute("SELECT boss_key, started_srv, duration_s, outcome FROM fact_boss_encounter"
                       ).fetchall() == [("minotaur", on_the_map["srv"], 1.0, "died")]


def test_a_boss_named_on_a_screen_only_is_no_fight(warehouse_of):
    recording = Recording()
    recording.beat()
    recording.beat(state="talents", boss="minotaur")
    recording.beat(state="menu", boss=None)
    con = warehouse_of(recording)
    assert fights(con) == []
    assert con.execute("SELECT bosses_faced FROM fact_run").fetchall() == [(0,)]
