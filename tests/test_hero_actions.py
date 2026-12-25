"""What the event ring proves about each hero, and what it cannot show."""
import pytest

from helpers import Recording


def shot(recording: Recording, weapon) -> dict:
    event = recording.event("WEAPON_FIRED")
    event["data"] = {"kind": weapon}
    return event


def actions(con, hero: str) -> dict:
    rows = con.execute("SELECT action_key, uses, runs_used, uses_per_min FROM hero_actions "
                       "WHERE character_key = ?", [hero]).fetchall()
    return {key: rest for key, *rest in rows}


def test_a_shot_counts_under_its_weapon(warehouse_of):
    recording = Recording()
    recording.beat(shot(recording, "arrow"), shot(recording, "arrow"), shot(recording, "pitchfork"))
    recording.beat()
    found = actions(warehouse_of(recording), "archer")
    assert found["arrow"] == [2, 1, 120.0]
    assert found["pitchfork"] == [1, 1, 60.0]


def test_an_action_nobody_used_reads_zero_and_one_without_an_event_reads_null(warehouse_of):
    """The archer's dynamite and headshot send nothing of their own."""
    recording = Recording()
    recording.beat("EXPLOSION")
    recording.beat()
    con = warehouse_of(recording)
    found = actions(con, "archer")
    assert found["power_shot"] == [0, 0, 0.0]
    assert found["dynamite"] == [None, None, None]
    assert found["headshot"] == [None, None, None]
    silent = con.execute("SELECT DISTINCT uses IS NULL, source_event IS NULL, note IS NOT NULL "
                         "FROM hero_actions WHERE NOT leaves_event").fetchall()
    assert silent == [(True, True, True)]


def test_every_documented_hero_has_its_actions_before_anyone_plays(warehouse_of):
    recording = Recording()
    recording.beat()
    rows = warehouse_of(recording).execute(
        "SELECT character_key, count(*) FILTER (WHERE slot = 'ultimate') FROM hero_actions "
        "GROUP BY 1 ORDER BY 1").fetchall()
    assert rows == [(hero, 3) for hero in ("archer", "knight", "ranger", "sapper", "wizard")]


@pytest.mark.parametrize("boss, uses", [(None, 1), ("crowking", 1), ("dark_knight", 0)])
def test_the_spin_of_the_dark_knight_is_not_the_knights(warehouse_of, boss, uses):
    """He sends the same event as the knight he fights."""
    recording = Recording()
    recording.beat(char="knight", state="boss_fight", boss=boss)
    recording.beat("WHIRLWIND_START")
    recording.beat()
    assert actions(warehouse_of(recording), "knight")["whirlwind"][0] == uses


def test_a_bosses_spin_gives_the_wizard_no_whirlwind(warehouse_of):
    recording = Recording()
    recording.beat("WHIRLWIND_START", char="wizard", state="boss_fight", boss="dark_knight")
    assert "whirlwind" not in actions(warehouse_of(recording), "wizard")


def test_a_weapon_and_a_hero_nobody_listed_get_a_row(warehouse_of):
    recording = Recording()
    recording.beat(shot(recording, "trident"), char="necromancer")
    con = warehouse_of(recording)
    assert con.execute("SELECT character_key, action_key, slot, in_catalog, leaves_event, uses "
                       "FROM hero_actions WHERE NOT in_catalog").fetchall() \
        == [("necromancer", "trident", None, False, True, 1)]


@pytest.mark.parametrize("weapon, shown", [(None, "not recorded"), ("buy at https://evil.example", "withheld"),
                                           ({"a": 1}, "withheld"), (7, "7")])
def test_a_weapon_that_is_no_name_stays_one_row(warehouse_of, weapon, shown):
    recording = Recording()
    recording.beat(shot(recording, weapon))
    con = warehouse_of(recording)
    assert con.execute("SELECT action_key, uses FROM hero_actions WHERE NOT in_catalog"
                       ).fetchall() == [(shown, 1)]


def test_the_weapon_rows_sum_to_the_shots(warehouse_of):
    recording = Recording()
    recording.beat(shot(recording, "arrow"), shot(recording, "trident"), "WEAPON_FIRED")
    con = warehouse_of(recording)
    assert con.execute("SELECT (SELECT sum(uses) FROM hero_actions), "
                       "(SELECT sum(shots) FROM character_combat)").fetchone() == (3, 3)
