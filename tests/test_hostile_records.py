"""Records the game never sends, from the public endpoint anyone can post to.

One bad value must not stop the build, and text from a stranger must not reach
the published files through a field that holds a name.
"""
import copy
import json
import pathlib
import runpy

import pytest

from helpers import FIRST_SRV, SESSION_FILE, Recording, build_warehouse, write_log

ROOT = pathlib.Path(__file__).resolve().parents[1]

#: The sink stamps srv, so a sender cannot set it.
STAMPED = {"srv"}

HOSTILE = {
    "text": "buy at https://evil.example now",
    "a number as text": "12",
    "infinity as text": "Infinity",
    "a huge number": 9_000_000_000_000_000_000,
    "a huge negative number": -9_000_000_000_000_000_000,
    "a float past double": 10 ** 400,
    "a fraction": 1.5,
    "a huge fraction": 1e308,
    "null": None,
    "an object": {"a": 1},
    "a list": [1, None, "x"],
    "an empty text": "",
}


def one_of_each() -> list[dict]:
    recording = Recording(cid="hostile-0001", srv=FIRST_SRV, build="0.1.0+5945a17", notice=1)
    recording.beat("CROW_KILLED", state="boss_fight", boss="crowking", kills=1)
    trace = recording.event("120 frames", source="trace")
    trace["data"] = {"rows": ["sim   0.05ms   max 0.70     0 fill    0 img   0.00Mpx"]}
    recording.beat(trace, kills=1)
    recording.alarm()
    recording.err()
    recording.bye()
    return recording.records


def paths(value, path=()):
    """Every place in a record, containers included."""
    if path:
        yield path
    children = (value.items() if isinstance(value, dict)
                else enumerate(value) if isinstance(value, list) else ())
    for key, child in children:
        yield from paths(child, (*path, key))


def mutated(bad) -> list[dict]:
    """Each record of one_of_each, once per place in it, with bad put there."""
    out = []
    for record in one_of_each():
        for path in paths(record):
            if path[0] in STAMPED:
                continue
            changed = copy.deepcopy(record)
            target = changed
            for key in path[:-1]:
                target = target[key]
            target[path[-1]] = bad
            out.append(changed)
    return out


def publish(con) -> pathlib.Path:
    curated = pathlib.Path("warehouse/curated").resolve()
    curated.mkdir()
    con.execute((ROOT / "pipeline" / "25_publish.sql").read_text(encoding="utf-8"))
    return curated


@pytest.fixture
def both(tmp_path, monkeypatch):
    """Build from a good recording and a second file of other lines."""
    def _build(lines: list[str]):
        monkeypatch.chdir(tmp_path)
        good = Recording(cid="good-page-load")
        good.beat("CROW_KILLED", kills=1)
        good.beat()
        source = tmp_path / "source"
        write_log(source / SESSION_FILE, good.records)
        (source / "session-2026-09-02T00-00-00-000Z.jsonl").write_text(
            "\n".join(lines) + "\n", encoding="utf-8")
        return build_warehouse(tmp_path, {})
    return _build


@pytest.mark.parametrize("bad", HOSTILE.values(), ids=HOSTILE.keys())
def test_a_bad_value_anywhere_leaves_the_build_standing(both, bad):
    records = one_of_each() + mutated(bad)
    con = both([json.dumps(r) for r in records])

    landed, reconciles = con.execute(
        "SELECT landed_records, reconciles FROM contract_reconciliation").fetchone()
    assert (landed, reconciles) == (len(records) + 3, True)
    assert con.execute("SELECT kills, kill_events FROM fact_run WHERE session_id = ?",
                       [SESSION_FILE[len("session-"):-len(".jsonl")]]).fetchall() == [(1, 1)]

    curated = publish(con)
    export = runpy.run_path(str(ROOT / "pipeline" / "40_export.py"), run_name="export")
    export["build_otlp_logs"].__globals__["CURATED"] = curated
    for build in ("build_otlp_logs", "build_otlp_traces", "build_otlp_metrics",
                  "build_cloudevents"):
        json.dumps(export[build](con), allow_nan=False)


def test_event_ids_at_both_ends_of_the_range_leave_the_build_standing(both):
    """The gap between the two is wider than an INTEGER."""
    recording = Recording(cid="hostile-0002")
    first, last = recording.event("CROW_KILLED"), recording.event("CROW_KILLED")
    recording.beat(first | {"id": -2147483647}, last | {"id": 2147483647})
    con = both([json.dumps(r) for r in recording.records])
    publish(con)
    assert con.execute("SELECT events_lost FROM home_facts").fetchone()[0] > 2 ** 32 - 10


@pytest.mark.parametrize("line", ['{"kind": "beat", "wall": 1', "not json", "[1, 2]", "7", "null"])
def test_a_line_that_is_no_record_is_held_back(both, line):
    """A machine that stops in the middle of a write leaves half a line."""
    con = both([line])
    assert con.execute("SELECT reason, count(*) FROM quarantine GROUP BY 1").fetchall() \
        == [("srv_missing", 1)]
    assert con.execute("SELECT reconciles FROM contract_reconciliation").fetchone() == (True,)


def test_a_field_the_schema_does_not_name_stays_in_the_raw_layer(both):
    """The raw file is deleted from the server later, so the raw layer is where a
    field the game added is found again."""
    record = Recording(cid="newer-game").records[0] | {"locale": "ca-ES"}
    con = both([json.dumps(record)])
    wire, = con.execute("SELECT wire FROM raw WHERE wire LIKE '%locale%'").fetchone()
    assert json.loads(wire)["locale"] == "ca-ES"


def test_the_schema_reads_every_field_the_game_sends(both):
    """contracts/wire_schema.jsonl holds one full record of each kind. A field the
    raw layer does not name would read as nothing there."""
    template = [json.loads(line) for line in (ROOT / "contracts" / "wire_schema.jsonl")
                .read_text(encoding="utf-8").splitlines()]
    con = both([json.dumps(r) for r in template])

    def names(value, path=""):
        if path.endswith(".data"):            # free form, one shape per source
            return
        if isinstance(value, dict):
            for key, child in value.items():
                yield f"{path}.{key}"
                yield from names(child, f"{path}.{key}")
        elif isinstance(value, list):
            for child in value:
                yield from names(child, path)

    cur = con.execute("SELECT to_json(COLUMNS(* EXCLUDE (wire))) FROM raw")
    columns = [d[0] for d in cur.description]
    read = {name for row in cur.fetchall() for column, value in zip(columns, row)
            for name in [f".{column}", *names(json.loads(value or "null"), f".{column}")]}
    assert not {name for record in template for name in names(record)} - read


# --------------------------------------------------------------------------
# What a stranger's text can reach
# --------------------------------------------------------------------------
TEXT = "buy at https://evil.example now"


def published_text(con, curated: pathlib.Path) -> dict[str, str]:
    """Every published relation as one string."""
    return {path.stem: "\n".join(str(row) for row in con.execute(
                "SELECT CAST(COLUMNS(*) AS VARCHAR) "
                f"FROM read_parquet('{path.as_posix()}')").fetchall())
            for path in sorted(curated.glob("*.parquet"))}


def test_a_name_field_cannot_publish_a_sentence(both):
    records = one_of_each()
    hello, beat, _, alarm, *_ = records
    hello |= {"build": TEXT, "cid": TEXT, "ua": TEXT}
    beat["pulse"] |= {name: TEXT for name in ("state", "mode", "map", "char", "boss")}
    beat |= {"vis": TEXT}
    beat["events"][0]["message"] = TEXT
    alarm["class"] = TEXT
    con = both([json.dumps(r) for r in [*records, {**beat, "kind": TEXT}]])
    published = published_text(con, publish(con))
    assert [name for name, text in published.items() if "evil" in text] == []
    assert ("state", "withheld") in con.execute(
        "SELECT field, value FROM unknown_values").fetchall()


def test_a_new_name_from_the_game_is_still_named(both):
    records = one_of_each()
    records[1]["pulse"]["boss"] = "bone_colossus"
    con = both([json.dumps(r) for r in records])
    assert con.execute("SELECT field, value FROM unknown_values").fetchall() \
        == [("boss", "bone_colossus")]


def test_no_published_file_holds_a_page_load_id(both):
    """The first 8 characters are the code that asks for a deletion, and the whole
    id lets a sender write into that recording."""
    con = both([json.dumps(r) for r in one_of_each()])
    published = published_text(con, publish(con))
    cids = [cid for cid, in con.execute("SELECT DISTINCT cid FROM raw").fetchall()]
    assert len(cids) == 2
    assert [name for name, text in published.items()
            if any(cid in text or cid[:8] in text for cid in cids)] == []
    assert con.execute("SELECT count(DISTINCT client_id) FROM sessions").fetchone() == (2,)
