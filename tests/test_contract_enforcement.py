"""What the contract does to a record: hold it back, or keep it and flag it.

A broken record goes to quarantine and leaves every clean relation, so the two
counts add up to what landed with no filter. A record that carries a value the
contract does not know is not broken. It stays in every relation, and
unknown_values names the value.
"""
import pathlib

import pytest
import yaml

from helpers import FIRST_SRV, Recording

ROOT = pathlib.Path(__file__).resolve().parents[1]
CONTRACT = yaml.safe_load((ROOT / "contracts" / "flight_log.yml").read_text(encoding="utf-8"))
TYPED_SQL = (ROOT / "pipeline" / "10_typed.sql").read_text(encoding="utf-8")

REQUIRED = [(kind, field) for kind in CONTRACT["record_kinds"]
            for field in CONTRACT["required_fields"]["all"] + CONTRACT["required_fields"][kind]]


def one_of_each() -> Recording:
    """A valid page load that holds one record of every kind after a second hello,
    so a test can break any one of them, hello included."""
    recording = Recording()
    recording.beat("CROW_KILLED")
    recording.alarm()
    recording.err()
    recording.bye()
    return recording


def reconciliation(con) -> dict:
    cur = con.execute("SELECT * FROM contract_reconciliation")
    return dict(zip([c[0] for c in cur.description], cur.fetchone()))


def assert_held_back(con, reason: str, held: int = 1) -> None:
    """The claim a reader can check: three plain counts, no filter."""
    landed, clean, quarantined = con.execute(
        "SELECT (SELECT count(*) FROM landed), (SELECT count(*) FROM clean), "
        "       (SELECT count(*) FROM quarantine)").fetchone()
    assert clean + quarantined == landed
    assert quarantined == held
    assert {r[0] for r in con.execute("SELECT reason FROM quarantine").fetchall()} == {reason}
    counts = reconciliation(con)
    assert counts["reconciles"] is True
    assert (counts["landed_records"], counts["clean_records"], counts["quarantined_records"]) \
        == (landed, clean, quarantined)


# --------------------------------------------------------------------------
# Broken records
# --------------------------------------------------------------------------
@pytest.mark.parametrize("kind, field", REQUIRED, ids=lambda v: str(v))
def test_a_record_without_a_required_field_is_held_back(warehouse_of, kind, field):
    recording = one_of_each()
    [record] = [r for r in recording.records if r["kind"] == kind]
    del record[field]
    con = warehouse_of(Recording(cid="opens-the-file", srv=FIRST_SRV - 60_000), recording)
    assert_held_back(con, "srv_missing" if field == "srv" else "required_field_missing")
    if field != "srv":
        assert con.execute("SELECT detail FROM quarantine").fetchone() == (f"missing={field}",)


def test_the_required_fields_in_sql_are_the_contracts(warehouse_of):
    in_sql = set(warehouse_of(Recording()).execute(
        "SELECT kind, field FROM contract_required_fields").fetchall())
    in_yaml = {(kind, field) for kind, fields in CONTRACT["required_fields"].items()
               for field in fields}
    assert in_sql == in_yaml


def test_a_field_the_recorder_may_leave_out_is_not_required(warehouse_of):
    """The browser gives no stack when a page throws something that is not an
    Error, and a beat sent before the game is up carries pulse null."""
    recording = Recording()
    recording.beat()["pulse"] = None
    del recording.err()["stack"]
    recording.beat()
    con = warehouse_of(recording)
    assert con.execute("SELECT count(*) FROM quarantine").fetchone() == (0,)
    assert con.execute("SELECT count(*) FROM errors").fetchone() == (1,)


@pytest.mark.parametrize("kind, reason, over", [
    ("beat", "events_per_beat_over_cap", 401),
    ("bye", "events_per_bye_over_cap", 101),
    ("alarm", "trace_frames_over_cap", 121),
])
def test_a_record_over_a_cap_leaves_every_clean_relation(warehouse_of, kind, reason, over):
    """It used to sit in quarantine and in clean at once."""
    recording = one_of_each()
    [record] = [r for r in recording.records if r["kind"] == kind]
    if kind == "alarm":
        record["trace"]["frames"] = over
    else:
        record["events"] = [recording.event("PLAYER_HIT") for _ in range(over)]
    con = warehouse_of(recording)
    assert_held_back(con, reason)
    assert con.execute("SELECT count(*) FROM clean WHERE kind = ?", [kind]).fetchone() == (0,)


def test_a_record_that_breaks_two_rules_is_one_row(warehouse_of):
    recording = Recording()
    broken = recording.beat()
    broken["events"] = [recording.event("PLAYER_HIT") for _ in range(401)]
    del broken["vis"]
    con = warehouse_of(recording)
    assert_held_back(con, "required_field_missing")
    assert con.execute("SELECT detail FROM quarantine").fetchone() == ("missing=vis; events=401",)


def test_every_invariant_the_contract_names_is_enforced():
    """srv_monotonic_per_session was declared and no SQL ever checked it."""
    for invariant in CONTRACT["invariants"]:
        assert f"'{invariant['reason']}'" in TYPED_SQL, invariant["name"]


# --------------------------------------------------------------------------
# Unknown values
# --------------------------------------------------------------------------
def unknown(con) -> list[tuple]:
    return con.execute("SELECT field, value, records, first_srv, last_srv "
                       "FROM unknown_values ORDER BY field, value").fetchall()


@pytest.mark.parametrize("field", ["state", "mode", "map", "char", "boss"])
def test_an_unknown_pulse_value_is_kept_and_flagged(warehouse_of, field):
    recording = Recording()
    recording.beat()
    first = recording.beat(**{field: "brand_new"})["srv"]
    last = recording.beat()["srv"]
    con = warehouse_of(recording)
    assert unknown(con) == [(field, "brand_new", 2, first, last)]
    counts = reconciliation(con)
    assert (counts["flagged_records"], counts["quarantined_records"]) == (2, 0)
    assert counts["clean_records"] == counts["landed_records"] == 4
    assert con.execute(f'SELECT count(*) FROM pulses WHERE "{field}" = \'brand_new\''
                       ).fetchone() == (2,)


def test_a_pulse_with_no_state_is_flagged(warehouse_of):
    """NULL NOT IN (...) is NULL, so the old check passed this one in silence."""
    recording = Recording()
    recording.beat(state=None)
    assert [row[:3] for row in unknown(warehouse_of(recording))] == [("state", "<null>", 1)]


def test_no_boss_is_a_normal_pulse(warehouse_of):
    recording = Recording()
    recording.beat(boss=None)
    assert unknown(warehouse_of(recording)) == []


def test_an_unknown_alarm_class_is_kept_and_flagged(warehouse_of):
    recording = Recording()
    srv = recording.alarm("audio-stall")["srv"]
    con = warehouse_of(recording)
    assert unknown(con) == [("alarm_class", "audio-stall", 1, srv, srv)]
    assert con.execute("SELECT class, n FROM alarms_by_class").fetchall() == [("audio-stall", 1)]


def test_an_unknown_record_kind_is_flagged(warehouse_of):
    """No relation reads it, so the flag is the only sign it arrived."""
    recording = Recording()
    recording.beat()["kind"] = "note"
    assert [row[:3] for row in unknown(warehouse_of(recording))] == [("kind", "note", 1)]


def test_an_unknown_event_type_counts_records_not_occurrences(warehouse_of):
    recording = Recording()
    srv = recording.beat("DRAGON_SPAWNED", "DRAGON_SPAWNED", "CROW_KILLED")["srv"]
    con = warehouse_of(recording)
    assert unknown(con) == [("event", "DRAGON_SPAWNED", 1, srv, srv)]


def test_a_log_line_is_not_an_event_type(warehouse_of):
    """The ring also carries the recorder, the tracer and the state changes. Only
    the entries the game's EventBus wrote are game events."""
    recording = Recording()
    recording.beat(recording.event("tab visible", source="recorder"),
                   recording.event("1 frames", source="trace"),
                   recording.event("menu -> playing", source="transitionTo"))
    assert unknown(warehouse_of(recording)) == []


def test_one_record_with_two_unknown_values_is_one_flagged_record(warehouse_of):
    recording = Recording()
    recording.beat(map="moon", char="paladin")
    con = warehouse_of(recording)
    assert [row[:3] for row in unknown(con)] == [("char", "paladin", 1), ("map", "moon", 1)]
    assert reconciliation(con)["flagged_records"] == 1


def test_an_unlisted_origin_is_flagged_and_keeps_its_page_load(warehouse_of):
    recording = Recording()
    recording.records[0]["href"] = "https://someone.example/game"
    con = warehouse_of(recording)
    assert [row[:3] for row in unknown(con)] == [("origin", "https://someone.example", 1)]
    assert reconciliation(con)["quarantined_records"] == 0
    assert con.execute("SELECT origin_kind, origin_may_publish FROM sessions").fetchall() \
        == [("unlisted", False)]


def test_the_published_flag_withholds_the_origin(warehouse_of):
    """The boundary that withholds sessions.origin has to hold for the flag too."""
    recording = Recording()
    recording.records[0]["href"] = "https://someone.example/game"
    con = warehouse_of(recording)
    pathlib.Path("warehouse/curated").mkdir()
    con.execute((ROOT / "pipeline" / "25_publish.sql").read_text(encoding="utf-8"))
    published = con.execute("SELECT field, value FROM "
                            "read_parquet('warehouse/curated/unknown_values.parquet')").fetchall()
    assert published == [("origin", "withheld")]


# --------------------------------------------------------------------------
# An unknown value must not make anything vanish from gold
# --------------------------------------------------------------------------
def runs(con) -> list[tuple]:
    return con.execute("SELECT run_id, count(*) FROM run_pulse GROUP BY 1 ORDER BY 1").fetchall()


def test_an_unknown_screen_inside_a_run_stays_inside_that_run(warehouse_of):
    recording = Recording()
    recording.beat(state="playing")
    recording.beat(state="shop")
    recording.beat(state="shop")
    recording.beat(state="playing")
    con = warehouse_of(recording)
    assert [pulses for _, pulses in runs(con)] == [4]
    # The simulation clock stood still in the shop, so it adds no play time.
    assert con.execute("SELECT duration_s, sim_active_s FROM fact_run").fetchone() == (3.0, 1.0)


def test_an_unknown_state_that_moves_the_clock_is_play(warehouse_of):
    """A new way to play, entered from the menu. No known state came before it."""
    recording = Recording()
    recording.beat(state="menu")
    recording.beat(state="duel", t=1.0)
    recording.beat(state="duel", t=2.0)
    recording.beat(state="duel", t=2.0)          # a pause inside the state
    recording.beat(state="duel", t=3.0)
    recording.beat(state="gameover")
    con = warehouse_of(recording)
    assert [pulses for _, pulses in runs(con)] == [4]
    assert con.execute("SELECT outcome, sim_active_s FROM fact_run").fetchone() == ("died", 2.0)


def test_an_unknown_screen_outside_a_run_opens_no_run(warehouse_of):
    recording = Recording()
    recording.beat(state="menu")
    recording.beat(state="lobby")
    recording.beat(state="lobby")
    con = warehouse_of(recording)
    assert runs(con) == []
    assert con.execute("SELECT count(*) FROM pulses").fetchone() == (3,)


def test_an_unknown_character_keeps_a_row_in_every_character_view(warehouse_of):
    recording = Recording()
    recording.beat("WEAPON_FIRED", char="paladin")
    recording.beat()
    con = warehouse_of(recording)
    assert con.execute("SELECT description, runs FROM character_usage "
                       "WHERE character_key = 'paladin'").fetchall() == [(None, 1)]
    assert con.execute("SELECT shots FROM character_combat "
                       "WHERE character_key = 'paladin'").fetchall() == [(1,)]


def test_two_beats_in_one_millisecond_keep_the_order_the_page_sent_them(warehouse_of):
    """A throttled tab delivers beats together. Ordered on srv alone, the two can
    swap, and the number of pulses in each run changes between builds."""
    recording = Recording()
    recording.beat(state="playing")
    recording.beat(state="talents")
    recording.beat(state="menu")
    recording.beat(state="playing")
    talents, menu = recording.records[2], recording.records[3]
    talents["srv"] = menu["srv"]
    recording.records[2:4] = [menu, talents]     # the writes finished the other way round
    assert [pulses for _, pulses in runs(warehouse_of(recording))] == [2, 1]
