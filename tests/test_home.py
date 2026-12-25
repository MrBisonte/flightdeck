"""The headline row of Home: the whole warehouse, once."""
from helpers import Recording
from test_page_totals import scored


def test_home_counts_the_whole_warehouse(warehouse_of):
    first, second = scored()
    first.beat(state="menu", map="sky_temple")
    first.records.append({"kind": "beat", "cid": first.cid, "srv": first.srv + 1, "wall": 1})
    con = warehouse_of(first, second)
    row = con.execute("""
        SELECT landed_records, clean_records, quarantined_records, flagged_records, reconciles,
               page_loads, public_page_loads, runs, deaths, kill_events, minutes_played,
               heroes_played, heroes_documented, maps_reached, maps_documented, unknown_values,
               builds, latest_build
        FROM home_facts""").fetchall()
    assert row == [(12, 11, 1, 1, True, 2, 0, 2, 1, 5, 0.1, 2, 5, 1, 5, 1, 0, "before versions")]


def test_home_stands_on_an_empty_recording(warehouse_of):
    con = warehouse_of(Recording())
    assert con.execute("SELECT runs, minutes_played, kill_events, events_received, events_lost, "
                       "boss_encounters, page_loads FROM home_facts").fetchall() == [(0, 0.0, 0, 0, 0, 0, 1)]


def test_a_silent_page_with_a_visible_tab_is_an_unexplained_gap(warehouse_of):
    recording = Recording()
    recording.beat()
    recording.srv += 60_000
    recording.beat()
    recording.srv += 60_000
    recording.beat()["vis"] = "hidden"
    con = warehouse_of(recording)
    assert con.execute("SELECT gaps, unexplained_gaps FROM home_facts").fetchall() == [(2, 1)]
