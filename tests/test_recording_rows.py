"""What enters the public recording store, and what does not.

The store is a public file and the server that feeds it takes a POST from
anybody, so every test here starts from what a stranger could send.
"""
import json
import pathlib
import sys

import duckdb
import pytest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "scripts"))

from helpers import Recording, write_log
from recording_rows import CodeKey, PageLoad, RecordingError, Refusal, Refused, SafeRows
from recording_rules import LIMITS, MAX_HELD_KEYS, Names, most_events
from test_hostile_records import HOSTILE, mutated

CID = "06c7a45a-a550-468f-836b-729691f60b54"
SESSION = "2026-12-25T01-02-03-456Z"
NAME = f"session-{SESSION}_{CID}.jsonl"
KEY = "not-a-real-key-" * 3
ROOT = pathlib.Path(__file__).resolve().parents[1]
TEXT = "buy at https://evil.example now"
#: One word, which the rule for a name of the pipeline accepts.
WORD = "Jane-Doe-of-12-Main-Street"
#: The names of the contract alone, as when the game publishes no schema.
NAMES = Names.of(None)


def full_recording(cid: str = CID) -> list[dict]:
    """One record of each kind, with every field the raw layer names."""
    recording = Recording(cid=cid, build="0.1.0+5945a17", notice=1)
    recording.beat("CROW_KILLED", kills=1, boss="crowking")
    recording.alarm()
    recording.err()
    recording.bye()
    return recording.records


@pytest.fixture
def rows(tmp_path):
    """Run records through the rebuild. Returns the rows and the SafeRows."""
    def _rows(records, cid=CID, tail=b""):
        path = tmp_path / "recording.jsonl"
        write_log(path, records)
        with path.open("ab") as fh:
            fh.write(tail)
        safe = SafeRows(duckdb.connect(), CodeKey(KEY), NAMES)
        safe.read(path)
        safe.add(PageLoad(SESSION, cid))
        return safe._con.execute("SELECT * FROM fresh ORDER BY line_no").fetchall(), safe
    return _rows


def wires(rows) -> list[dict]:
    def refuse(name):
        raise AssertionError(f"{name} is not JSON")
    return [json.loads(row[4], parse_constant=refuse) for row in rows]


# --------------------------------------------------------------------------
# What survives
# --------------------------------------------------------------------------
def test_the_names_and_numbers_the_pipeline_reads_survive(rows):
    source = full_recording()
    hello, beat, alarm, _, bye = wires(rows(source)[0])
    assert (hello["build"], hello["notice"], hello["ua"], hello["srv"]) \
        == ("0.1.0+5945a17", 1, "Chrome", source[0]["srv"])
    assert beat["pulse"] == source[1]["pulse"]
    assert beat["events"][0]["message"] == "CROW_KILLED"
    assert beat["events"][0]["timestamp"] == source[1]["events"][0]["timestamp"]
    assert alarm["trace"] == source[2]["trace"]
    assert {k: v for k, v in alarm["blockers"].items()} == source[2]["blockers"]
    assert bye["kind"] == "bye"


def test_a_clock_is_written_as_a_whole_number(rows):
    first = rows(full_recording())[0][0][4]
    assert f'"srv":{full_recording()[0]["srv"]},' in first


def test_the_line_number_follows_the_file(rows):
    recording = Recording(cid=CID)
    for _ in range(5000):
        recording.beat()
    found = rows(recording.records)[0]
    assert [row[3] for row in found] == list(range(1, 5002))
    assert [w["srv"] for w in wires(found)] == [r["srv"] for r in recording.records]


# --------------------------------------------------------------------------
# What does not
# --------------------------------------------------------------------------
def test_no_page_load_id_survives(rows):
    found, _ = rows(full_recording())
    assert not any(CID in str(row) or CID[:8] in str(row) for row in found)
    assert {w["cid"] for w in wires(found)} == {found[0][1]}


def test_a_message_and_a_stack_are_withheld_even_as_one_word(rows):
    records = full_recording()
    records[3] |= {"msg": "alex", "stack": "alex"}
    records[1]["events"].append({"id": 2, "level": "error", "timestamp": 1, "source": "window",
                                 "message": "alex", "data": {"file": "alex"}})
    found, _ = rows(records)
    assert not any("alex" in row[4] for row in found)
    assert wires(found)[3]["msg"] == "withheld"


@pytest.mark.parametrize("href, kept", [
    ("https://mrbisonte.github.io/crow-archer/?rec=1&name=alex", "https://mrbisonte.github.io/"),
    ("https://crow-archer.fly.dev", "https://crow-archer.fly.dev/"),
    ("http://localhost:8090/x", "http://localhost/"),
    ("http://127.0.0.1:8082/", "http://localhost/"),
    ("http://192.168.1.50:5173/alex", "http://masked.invalid/"),
    ("https://mrbisonte.github.io.evil.example/", "http://masked.invalid/"),
    ("https://alex@mrbisonte.github.io/", "http://masked.invalid/"),
    ("see https://mrbisonte.github.io/", "withheld"), ("", "withheld"), (None, None)])
def test_an_origin_survives_only_when_the_reference_publishes_it(rows, href, kept):
    records = full_recording()
    records[0]["href"] = href
    assert wires(rows(records)[0])[0]["href"] == kept


def with_data(source: str, message: str, data) -> list[dict]:
    """A recording whose one event carries this."""
    recording = Recording(cid=CID, notice=1)
    event = recording.event(message, source=source)
    recording.beat({**event, "data": data})
    return recording.records


def event_of(rows, *args) -> dict:
    return wires(rows(with_data(*args))[0])[1]["events"][0]


@pytest.mark.parametrize("sent, kept", [
    ("arrow", "arrow"), ("forest", "forest"), (TEXT, "withheld"), (WORD, "withheld"),
    (7, "withheld")])
def test_a_game_event_keeps_a_kind_that_the_game_has(rows, sent, kept):
    assert event_of(rows, "EventBus", "WEAPON_FIRED", {"kind": sent})["data"] == {"kind": kept}


@pytest.mark.parametrize("source", ["window", "trace", WORD])
def test_only_a_game_event_keeps_a_kind(rows, source):
    assert event_of(rows, source, "x", {"kind": "arrow"})["data"] == {}


ROW = "sim        0.05ms   max 0.70     3 fill    2 img   0.01Mpx"


def test_a_trace_keeps_its_frames_and_the_numbers_of_each_row(rows):
    event = event_of(rows, "trace", "120 frames", {"rows": [ROW, TEXT, ROW + " " + TEXT]})
    assert event["message"] == "120 frames"
    assert event["data"] == {"rows": ["sim 0.05ms max 0.7 3 fill 2 img 0.01Mpx"] * 2}


@pytest.mark.parametrize("row", [
    TEXT, 7, None, {"a": TEXT}, ROW.replace("0.05", "0.0.5"), ROW.replace("0.05", "9" * 400),
    ROW.replace("3 fill", "9" * 40 + " fill")])
def test_a_trace_row_that_does_not_parse_is_dropped(rows, row):
    assert event_of(rows, "trace", "120 frames", {"rows": [row, ROW]})["data"]["rows"] \
        == ["sim 0.05ms max 0.7 3 fill 2 img 0.01Mpx"]


@pytest.mark.parametrize("message, kept", [
    ("1 frames", "1 frames"), ("120 frames, " + TEXT, "120 frames"), (TEXT, "withheld"),
    ("alex", "withheld"), ("9" * 40 + " frames", "withheld")])
def test_a_trace_message_keeps_only_its_number(rows, message, kept):
    assert event_of(rows, "trace", message, {})["message"] == kept


@pytest.mark.parametrize("data", [TEXT, 7, [TEXT], None, {"rows": TEXT}, {"rows": {"a": TEXT}}])
def test_data_of_another_shape_leaves_no_text(rows, data):
    assert not event_of(rows, "trace", "120 frames", data)["data"]


def test_rows_of_another_source_and_other_keys_are_dropped(rows):
    found, safe = rows(with_data("window", "x", {"rows": [ROW], "file": "alex", TEXT: 1}))
    assert wires(found)[1]["events"][0]["data"] == {}
    assert safe.unread_fields == {"events.data.file"}


def test_a_full_user_agent_becomes_its_family(rows):
    records = full_recording()
    records[0]["ua"] = "Mozilla/5.0 (Windows NT 10.0) Chrome/141.0 Safari/537.36 Edg/141.0"
    assert wires(rows(records)[0])[0]["ua"] == "Edge"


@pytest.mark.parametrize("bad", HOSTILE.values(), ids=HOSTILE.keys())
def test_a_bad_value_anywhere_leaves_valid_json_and_no_text(rows, bad):
    records = [{**r, "cid": CID} for r in full_recording() + mutated(bad)]
    found, _ = rows(records)
    assert len(found) == len(records)
    assert not any("evil" in row[4] for row in found)
    wires(found)


def test_text_in_every_place_at_once_never_reaches_the_store(rows):
    def poison(value):
        if isinstance(value, dict):
            return {**{k: poison(v) for k, v in value.items()}, TEXT: TEXT, "extra": TEXT}
        return [poison(v) for v in value] if isinstance(value, list) else TEXT
    found, safe = rows([{**poison(r), "cid": CID} for r in full_recording()])
    assert not any("evil" in str(row) for row in found)
    assert not any("evil" in name for name in safe.unread_fields)


@pytest.mark.parametrize("tail", [
    b'{"kind":"beat","cid":"' + CID.encode() + b'","wall":1', b"not json\n", b"\xff\xfe\x00\n",
    b"[" * 200_000 + b"\n", b'{"a":' * 50_000 + b"\n", b"null\n", b"7\n",
], ids=["half a line", "text", "not UTF-8", "deep list", "deep object", "null", "a number"])
def test_a_line_that_is_no_record_is_left_out(rows, tail):
    found, safe = rows(full_recording(), tail=tail)
    assert len(found) == 5
    assert safe.lines_left_out(PageLoad(SESSION, CID)) == 1


def test_a_record_of_another_page_load_is_left_out(rows):
    found, _ = rows(full_recording() + full_recording(cid="another-page-load"))
    assert len(found) == 5


def test_a_file_without_a_record_is_refused(rows):
    with pytest.raises(Refused) as refused:
        rows(full_recording(cid="another-page-load"))
    assert refused.value.reason is Refusal.NO_RECORDS


def test_a_field_the_raw_layer_does_not_name_is_dropped_and_named(rows):
    records = full_recording()
    records[0]["locale"] = "ca-ES"
    records[1]["pulse"]["stamina"] = 4
    records[1]["events"][0]["frame"] = 4
    records[2]["trace"]["spans"]["sim"]["gpu"] = 4
    found, safe = rows(records)
    assert safe.unread_fields == {"locale", "pulse.stamina", "events.frame", "trace.spans.gpu"}
    assert not any("ca-ES" in row[4] or "stamina" in row[4] for row in found)


# --------------------------------------------------------------------------
# A name is one that the contract or the game lists
# --------------------------------------------------------------------------
NAME_PLACES = [("kind",), ("vis",), ("class",), ("pulse", "state"), ("pulse", "mode"),
               ("pulse", "map"), ("pulse", "char"), ("pulse", "boss"), ("blockers", "state"),
               ("blockers", "char"), ("blockers", "map"), ("blockers", "snipeKeyName"),
               ("trace", "level")]


def put(record: dict, place: tuple, value) -> None:
    for key in place[:-1]:
        record = record[key]
    record[place[-1]] = value


def all_text(found) -> str:
    return "\n".join(row[4] for row in found)


@pytest.mark.parametrize("place", NAME_PLACES, ids=".".join)
def test_a_word_that_no_list_has_is_withheld(rows, place):
    records = full_recording()
    holders = [r for r in records if place[0] in r and (len(place) == 1 or r[place[0]])]
    for record in holders:
        put(record, place, WORD)
    found, _ = rows(records)
    assert holders and len(found) == len(records)
    assert "Jane" not in all_text(found)
    assert all_text(found).count("withheld") >= len(holders)


def test_an_event_name_that_no_list_has_is_withheld(rows):
    assert event_of(rows, "EventBus", WORD, {})["message"] == "withheld"
    assert event_of(rows, "EventBus", "CROW_KILLED", {})["message"] == "CROW_KILLED"


def test_a_name_that_the_game_added_today_is_kept(tmp_path):
    """The contract does not have it yet, so the pipeline flags it."""
    game = json.loads((ROOT / "contracts" / "game_schema.json").read_text(encoding="utf-8"))
    game["enums"]["boss"] += ["bone_colossus", TEXT, 7 * "long-name-"]
    recording = Recording(cid=CID, notice=1)
    recording.beat(boss="bone_colossus")
    recording.beat(boss=TEXT)
    recording.beat(boss=7 * "long-name-")
    write_log(tmp_path / "recording.jsonl", recording.records)
    safe = SafeRows(duckdb.connect(), CodeKey(KEY), Names.of(game))
    safe.read(tmp_path / "recording.jsonl")
    safe.add(PageLoad(SESSION, CID))
    bosses = [json.loads(wire)["pulse"]["boss"] for wire, in safe._con.execute(
        "SELECT wire FROM fresh WHERE line_no > 1 ORDER BY line_no").fetchall()]
    assert bosses == ["bone_colossus", "withheld", "withheld"]


@pytest.mark.parametrize("schema", [{}, {"enums": {}}, {"enums": {"boss": [7]}}, [], "text", 7])
def test_a_game_schema_of_another_shape_is_refused(schema):
    with pytest.raises(ValueError):
        Names.of(schema)


# --------------------------------------------------------------------------
# Debug data: a known value or `withheld`, and no list without an end
# --------------------------------------------------------------------------
def alarm_of(rows, change) -> dict:
    """The alarm of a recording, after change and after the rebuild."""
    recording = Recording(cid=CID, notice=1)
    change(recording.alarm())
    return wires(rows(recording.records)[0])[1]


def test_a_held_key_is_a_key_of_a_keyboard_or_withheld(rows):
    def change(alarm):
        alarm["blockers"] |= {"heldKeys": ["w", " ", "Shift", "ArrowUp", WORD, "lives-at"],
                              "snipeKeyName": "Shift"}
    blockers = alarm_of(rows, change)["blockers"]
    assert blockers["heldKeys"] \
        == [" ", "ArrowUp", "Shift", "w", "withheld", "withheld"]
    assert blockers["snipeKeyName"] == "Shift"


def test_every_held_key_counts_once(rows):
    """The pipeline counts them, so two keys with no name in a list stay two."""
    def change(alarm):
        alarm["blockers"]["heldKeys"] = ["w", ",", ".", ",", "w", None]
    assert alarm_of(rows, change)["blockers"]["heldKeys"] == ["w", "withheld", "withheld"]


def test_the_held_keys_cannot_spell_a_text(rows):
    """One of each key, in the order of the alphabet, and no more than two hands hold."""
    sent = list("janedoelivesat12mainstreet") * 40

    def change(alarm):
        alarm["blockers"]["heldKeys"] = sent
    assert alarm_of(rows, change)["blockers"]["heldKeys"] == sorted(set(sent))[:MAX_HELD_KEYS]


def test_a_span_has_a_name_of_the_contract_or_is_dropped(rows):
    def change(alarm):
        section = alarm["trace"]["spans"]["sim"]
        alarm["trace"]["spans"] = {"sim": section, WORD: section, "hud": section,
                                   "withheld": section}
    assert sorted(alarm_of(rows, change)["trace"]["spans"]) == ["hud", "sim"]


def test_a_trace_row_of_another_span_is_dropped_and_the_rows_have_an_end(rows):
    other = ROW.replace("sim", "Jane")
    event = event_of(rows, "trace", "120 frames", {"rows": [other, ROW, other] + [ROW] * 500})
    assert event["data"]["rows"] == ["sim 0.05ms max 0.7 3 fill 2 img 0.01Mpx"] * 6


@pytest.mark.parametrize("field, known", [
    ("level", "warn"), ("source", "transitionTo"), ("code", "no-frames"), ("code", "uncaught")])
def test_a_tag_of_a_log_line_is_one_the_game_writes_or_withheld(rows, field, known):
    def sent(value):
        recording = Recording(cid=CID, notice=1)
        recording.beat(recording.event("x", source="window") | {field: value})
        return wires(rows(recording.records)[0])[1]["events"][0][field]
    assert (sent(known), sent(WORD), sent(None)) == (known, "withheld", None)


def test_a_record_holds_no_more_events_than_the_contract_can_count(rows):
    """One more than the cap, so the contract still sees that the cap is broken."""
    recording = Recording(cid=CID, notice=1)
    recording.beat(*["CROW_KILLED"] * 5000)
    assert most_events() == 401
    assert len(wires(rows(recording.records)[0])[1]["events"]) == most_events()


def test_words_in_every_place_at_once_never_reach_the_store(rows):
    def poison(value):
        if isinstance(value, dict):
            return {k: poison(v) for k, v in value.items()} | {WORD: WORD}
        return [poison(v) for v in value] + [WORD] * 3 if isinstance(value, list) else WORD
    found, safe = rows([{**poison(r), "cid": CID} for r in full_recording()])
    assert len(found) == 5
    assert "Jane" not in all_text(found)


# --------------------------------------------------------------------------
# A number is inside the range of its field
# --------------------------------------------------------------------------
def numbers(value, path=""):
    """Every number of a record, with its place as LIMITS names it."""
    if isinstance(value, dict):
        for key, child in value.items():
            # A span is a key of a map, so its name is no part of the place.
            a_span = path == "trace.spans" and isinstance(child, dict)
            yield from numbers(child, path if a_span else f"{path}.{key}".lstrip("."))
    elif isinstance(value, list):
        for child in value:
            yield from numbers(child, path)
    elif isinstance(value, (int, float)) and not isinstance(value, bool):
        yield path, value


def test_every_number_of_the_wire_has_a_range_and_a_real_value_is_inside():
    lines = (ROOT / "contracts" / "wire_schema.jsonl").read_text(encoding="utf-8").splitlines()
    found = {(path, value) for line in lines for path, value in numbers(json.loads(line))
             if path != "srv" and not path.startswith("events.data.")}
    assert {path for path, _ in found} - set(LIMITS) == set()
    assert [(path, value) for path, value in found
            if not LIMITS[path][0] <= value <= LIMITS[path][1]] == []


@pytest.mark.parametrize("place, path", [
    (("pulse", "kills"), "pulse.kills"), (("pulse", "hp"), "pulse.hp"), (("wall",), "wall"),
    (("pulse", "t"), "pulse.t"), (("raf",), "raf")])
def test_a_number_outside_its_range_becomes_null(rows, place, path):
    low, high = LIMITS[path]
    kept = []
    for value in (low, high, low - 1, high + 1, 2147483647):
        recording = Recording(cid=CID, notice=1)
        put(recording.beat(), place, value)
        wire = wires(rows(recording.records)[0])[1]
        for key in place:
            wire = wire[key]
        kept.append(wire)
    assert kept == [low, high, None, None, None]


def test_a_trace_row_with_a_number_outside_its_range_is_dropped(rows):
    huge = ROW.replace("0.70", "9999999.0")
    assert event_of(rows, "trace", "120 frames", {"rows": [huge, ROW]})["data"]["rows"] \
        == ["sim 0.05ms max 0.7 3 fill 2 img 0.01Mpx"]


# --------------------------------------------------------------------------
# The notice, the name and the code
# --------------------------------------------------------------------------
@pytest.mark.parametrize("hello", [{}, {"notice": 0}, {"notice": "yes"}, {"notice": None}])
def test_a_player_who_saw_no_notice_is_not_published(tmp_path, hello):
    path = tmp_path / "r.jsonl"
    write_log(path, Recording(cid=CID, **hello).records)
    safe = SafeRows(duckdb.connect(), CodeKey(KEY), NAMES)
    safe.read(path)
    with pytest.raises(Refused) as refused:
        safe.require_notice(PageLoad(SESSION, CID))
    assert refused.value.reason is Refusal.NO_NOTICE


def test_the_name_gives_the_session_and_the_month():
    page = PageLoad.from_name(NAME)
    assert (page.session_id, page.month, page.code) == (SESSION, "2026-12", CID[:8])
    assert CID not in repr(page)


@pytest.mark.parametrize("name", [
    f"session-{SESSION}.jsonl", f"session-{SESSION}_short.jsonl", f"session-{SESSION}_a_b.jsonl",
    "session-later_06c7a45a.jsonl", NAME + "\n", "../" + NAME, NAME + "/x"])
def test_another_name_gives_no_page_load(name):
    assert PageLoad.from_name(name) is None


def test_a_code_finds_its_tag_only_with_the_key():
    key = CodeKey(KEY)
    assert key.tag(CID[:8]) == key.tag("06c7a45a") != CodeKey(KEY + "x").tag("06c7a45a")
    assert len(key.tag("06c7a45a")) == 32


@pytest.mark.parametrize("secret", ["", "short"])
def test_a_missing_or_short_key_is_an_error_with_a_hint(secret):
    with pytest.raises(RecordingError) as error:
        CodeKey(secret)
    assert "openssl" in error.value.hint
