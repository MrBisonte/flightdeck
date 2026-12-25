"""The pipeline must read both generations of the wire format.

The committed fixtures were recorded before the recorder minted a per page
client id. Newer logs carry `cid`. Both have to work, and the difference has to
be visible rather than silently papered over, which is what
`has_native_client_id` is for.

These tests run the real pipeline SQL against small purpose-built logs.
"""
import pathlib
import shutil

import duckdb
import pytest

from helpers import page_load_hash, write_log

ROOT = pathlib.Path(__file__).resolve().parents[1]
RAW_SQL = (ROOT / "pipeline" / "00_raw.sql").read_text(encoding="utf-8")
TYPED_SQL = (ROOT / "pipeline" / "10_typed.sql").read_text(encoding="utf-8")


def session(with_cid: str | None) -> list[dict]:
    """One page load: hello, a beat, a goodbye."""
    extra = {"cid": with_cid} if with_cid else {}
    return [
        {"kind": "hello", "wall": 1_788_000_000_000, "href": "http://localhost/",
         "ua": "Chrome", "dpr": 1, "srv": 1_788_000_000_001, **extra},
        {"kind": "beat", "wall": 1_788_000_001_000, "perf": 1000, "raf": 60,
         "vis": "visible",
         "pulse": {"state": "playing", "mode": "brawl", "map": "forest",
                   "char": "archer", "t": 1.0, "lastTs": 1000, "live": True,
                   "held": 0, "hp": 9, "kills": 0, "crows": 3, "skels": 0,
                   "soldiers": 0, "arrows": 0, "boss": None},
         "events": [], "srv": 1_788_000_001_001, **extra},
        {"kind": "bye", "wall": 1_788_000_002_000, "events": [],
         "srv": 1_788_000_002_001, **extra},
    ]


@pytest.fixture
def run_pipeline(tmp_path, monkeypatch):
    """Run the real raw and typed SQL in an isolated working directory."""
    def _run(records: list[dict]):
        shutil.copytree(ROOT / "fixtures" / "reference", tmp_path / "fixtures" / "reference")
        shutil.copytree(ROOT / "contracts", tmp_path / "contracts")
        write_log(tmp_path / "source" / "session-2026-09-01T00-00-00-000Z.jsonl", records)
        (tmp_path / "warehouse").mkdir(exist_ok=True)
        monkeypatch.chdir(tmp_path)
        con = duckdb.connect()
        con.execute("SET variable raw_glob = 'source/*.jsonl'")
        con.execute(RAW_SQL)
        con.execute(TYPED_SQL)
        return con
    return _run


def test_new_format_uses_the_recorders_own_client_id(run_pipeline):
    con = run_pipeline(session(with_cid="abc-123"))
    rows = con.execute(
        "SELECT client_id, has_native_client_id FROM sessions"
    ).fetchall()
    assert rows == [(page_load_hash("abc-123"), True)]


def test_old_format_derives_a_client_id_and_says_so(run_pipeline):
    con = run_pipeline(session(with_cid=None))
    client_id, native = con.execute(
        "SELECT client_id, has_native_client_id FROM sessions"
    ).fetchone()
    assert native is False
    assert client_id.endswith("#1"), "derived ids are keyed on the hello count"


def test_both_generations_in_one_run(run_pipeline):
    """A log written across a recorder upgrade must not break the load."""
    records = session(with_cid=None)
    second = session(with_cid="new-gen")
    for rec in second:                      # keep srv strictly increasing
        rec["srv"] += 10_000
        rec["wall"] += 10_000
    con = run_pipeline(records + second)

    rows = con.execute(
        "SELECT client_id, has_native_client_id FROM sessions ORDER BY page_load_seq"
    ).fetchall()
    assert len(rows) == 2
    assert rows[0][1] is False and rows[0][0].endswith("#1")
    assert rows[1] == (page_load_hash("new-gen"), True)


def test_the_contract_still_reconciles_on_a_new_format_log(run_pipeline):
    con = run_pipeline(session(with_cid="abc-123"))
    assert con.execute("SELECT reconciles FROM contract_reconciliation").fetchone()[0] is True


def test_an_orphan_goodbye_is_quarantined_not_dropped(run_pipeline):
    """A page that outlived its dev server sends bye into a file with no hello."""
    orphan = [{"kind": "bye", "wall": 1_787_999_999_000, "events": [],
               "srv": 1_787_999_999_001}]
    con = run_pipeline(orphan + session(with_cid="abc-123"))

    reason, = con.execute("SELECT reason FROM quarantine").fetchone()
    assert reason == "orphan_record_no_hello"
    assert con.execute("SELECT reconciles FROM contract_reconciliation").fetchone()[0] is True


def test_a_state_outside_the_contract_is_flagged_and_kept(run_pipeline):
    records = session(with_cid="abc-123")
    records[1]["pulse"]["state"] = "not_a_real_state"
    con = run_pipeline(records)

    assert con.execute("SELECT field, value, records FROM unknown_values").fetchall() \
        == [("state", "not_a_real_state", 1)]
    assert con.execute("SELECT count(*) FROM quarantine").fetchone() == (0,)
    assert con.execute("SELECT count(*) FROM pulses").fetchone() == (1,)


def test_a_beat_over_the_event_cap_is_quarantined(run_pipeline):
    records = session(with_cid="abc-123")
    records[1]["events"] = [
        {"id": i, "level": "debug", "timestamp": 1, "source": "EventBus",
         "message": "x", "data": {}, "code": None}
        for i in range(1, 402)                      # cap is 400
    ]
    con = run_pipeline(records)

    reasons = [r[0] for r in con.execute("SELECT reason FROM quarantine").fetchall()]
    assert "events_per_beat_over_cap" in reasons


def test_a_uuid_client_id_is_read_as_text(run_pipeline):
    """crypto.randomUUID output must not change the column type.

    A reader that infers types makes a UUID of a value that looks like one. The
    recorder's fallback id, used where the context is not secure, is a plain
    string. Two captures would then produce Parquet partitions with different
    types for the same column. The raw layer names the type, so both land as
    text.
    """
    con = run_pipeline(session(with_cid="00a71a80-8ac9-4ecd-8b7d-c2998328d48f"))

    column_type, = con.execute(
        "SELECT column_type FROM (DESCRIBE SELECT cid FROM raw)"
    ).fetchone()
    assert column_type == "VARCHAR", f"cid landed as {column_type}, not text"

    client_id, native = con.execute(
        "SELECT client_id, has_native_client_id FROM sessions"
    ).fetchone()
    assert client_id == page_load_hash("00a71a80-8ac9-4ecd-8b7d-c2998328d48f")
    assert native is True


def test_uuid_and_fallback_ids_coexist(run_pipeline):
    """A secure context capture and a fallback capture must load together."""
    first = session(with_cid="00a71a80-8ac9-4ecd-8b7d-c2998328d48f")
    second = session(with_cid="cid-m1x2y3-ab12cd34")
    for rec in second:
        rec["srv"] += 10_000
        rec["wall"] += 10_000

    con = run_pipeline(first + second)
    ids = [r[0] for r in con.execute(
        "SELECT client_id FROM sessions ORDER BY page_load_seq").fetchall()]
    assert ids == [page_load_hash("00a71a80-8ac9-4ecd-8b7d-c2998328d48f"),
                   page_load_hash("cid-m1x2y3-ab12cd34")]


def interleaved() -> list[dict]:
    """Two page loads open at once, their records interleaved by arrival.

    What a shared sink sees the moment two people play. The first client opens,
    stays in `menu` and keeps beating; the second opens a second later and
    plays. Both post to the same file, so the lines alternate.
    """
    def beat(cid: str, srv: int, state: str) -> dict:
        return {
            "kind": "beat", "cid": cid, "wall": srv - 1, "perf": 1000, "raf": 60,
            "vis": "visible",
            "pulse": {"state": state, "mode": "brawl", "map": "forest",
                      "char": "archer", "t": 1.0, "lastTs": 1000, "live": True,
                      "held": 0, "hp": 9, "kills": 0, "crows": 0, "skels": 0,
                      "soldiers": 0, "arrows": 0, "boss": None},
            "events": [], "srv": srv,
        }

    def hello(cid: str, srv: int) -> dict:
        return {"kind": "hello", "cid": cid, "wall": srv - 1, "href": "http://localhost/",
                "ua": "Chrome", "dpr": 1, "srv": srv}

    records = [hello("idle-tab", 1_788_000_000_000)]
    records += [beat("idle-tab", 1_788_000_000_000 + n * 1000, "menu") for n in range(1, 4)]
    records.append(hello("player", 1_788_000_001_500))
    for n in range(1, 4):
        records.append(beat("player", 1_788_000_001_500 + n * 1000, "playing"))
        records.append(beat("idle-tab", 1_788_000_004_000 + n * 1000, "menu"))
    return sorted(records, key=lambda r: r["srv"])


def test_two_page_loads_at_once_are_two_page_loads(run_pipeline):
    """DEF-16. Counting hello by arrival gave both of them the same number.

    Every window in this warehouse partitions on (session_id, page_load_seq),
    so one number across two browsers read as a single page load changing state
    once a second. On a real capture that turned one run into 333.
    """
    con = run_pipeline(interleaved())
    rows = con.execute(
        "SELECT page_load_seq, client_id, count(*) "
        "FROM clean GROUP BY ALL ORDER BY page_load_seq").fetchall()
    assert [(seq, client) for seq, client, _ in rows] \
        == [(1, page_load_hash("idle-tab")), (2, page_load_hash("player"))]


def test_page_load_seq_ranks_by_when_each_client_opened(run_pipeline):
    """The idle tab said hello first, so it is 1 even though it beats last."""
    con = run_pipeline(interleaved())
    first, = con.execute(
        "SELECT client_id FROM clean WHERE page_load_seq = 1 LIMIT 1").fetchone()
    assert first == page_load_hash("idle-tab")


def test_a_state_belongs_to_the_client_that_reported_it(run_pipeline):
    """The failure DEF-16 actually caused: one page load holding both states."""
    con = run_pipeline(interleaved())
    states = dict(con.execute(
        "SELECT page_load_seq, count(DISTINCT state) FROM pulses GROUP BY 1").fetchall())
    assert states == {1: 1, 2: 1}


def test_an_alarm_raised_while_a_key_is_held_loads(run_pipeline):
    """heldKeys names the keys down when the alarm fired. The raw layer once took
    its type from an empty list, read it as JSON, and the first real key name
    stopped the whole run."""
    hello, beat, bye = session(with_cid="abc-123")
    alarm = {
        "kind": "alarm", "class": "logic-freeze", "wall": 1_788_000_001_500,
        "perf": 1500, "pulse": beat["pulse"],
        "blockers": {"frozen": 0, "charging": False, "dashing": 0, "buried": False,
                     "snipeKeyHeld": False, "snipeKeyName": "Shift",
                     "heldKeys": ["d", "Shift"], "x": 80, "y": 528,
                     "state": "playing", "char": "archer", "map": "forest"},
        "trace": {"level": "off", "frames": 0, "spans": {}},
        "events": [], "srv": 1_788_000_001_501, "cid": "abc-123",
    }
    con = run_pipeline([hello, beat, alarm, bye])

    assert con.execute("SELECT held_key_count FROM blockers").fetchall() == [(2,)]
