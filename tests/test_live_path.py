"""The `--live` flag, end to end.

Three of the twelve logged defects came from this path and none of them had a
test. DEF-08 broke the path outright, DEF-09 typed a real client id wrongly,
and DEF-12 let a live capture reach the output unsanitized.

These tests run the real `demo.sh` against a synthetic capture that looks like
a live one: the new wire format with a real client id, a full user agent, and a
dev server origin in the fields a scrub that names its fields would miss.

`demo.sh` starts with `cd "$(dirname "$0")"`, so it always runs from the
directory holding it. The whole tree it needs is therefore copied into a
temporary directory, which keeps the repository warehouse out of reach.
"""
from __future__ import annotations

import contextlib
import os
import pathlib
import shutil
import subprocess

import pytest

from helpers import (copy_tree, page_load_hash, require_tools, run_demo, write_log,
                     write_store)

ROOT = pathlib.Path(__file__).resolve().parents[1]

#: A private address is easier to spot in a failure message than a hostname.
#: No reference row names it, so every route below has to mask it.
DEV_ORIGIN = "http://192.168.1.50:5173"

#: Listed and publishable. The published build, which is the case the whole
#: origin change exists for.
PUBLIC_ORIGIN = "https://mrbisonte.github.io"

#: Listed and withheld. The dev server keeps its origin on this disk and loses
#: it at the publish boundary, which is the other half of the decision.
DEV_PORT_ORIGIN = "http://localhost:8090"

CID_PUBLIC = "3f2a1c88-9b4e-4d21-8f7a-5c6d0e1b2a34"
CID_LOCAL = "7b1d4e02-6a35-4c19-9e28-1f3b5d7c9a06"
CID_TWIN_A = "c04f81aa-2d67-4b53-8a71-0e9c6b4d2f15"
CID_TWIN_B = "d15a92bb-3e78-4c64-9b82-1fad7c5e3a26"
TWIN_SESSION = "session-2026-09-11T09-00-00-000Z"
FULL_UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
           "(KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36 Edg/141.0.3537.57")

#: Everything demo.sh reads for `build`. The raw fixtures are not among them,
#: because `--live` replaces that source.
NEEDED = ("pipeline", "contracts", "scripts", "demo.sh")


def _pulse(t: int, kills: int) -> dict:
    return {"state": "playing", "mode": "brawl", "map": "forest",
            "char": "archer", "t": t, "lastTs": t * 1000, "live": True,
            "held": 0, "hp": 9, "kills": kills, "crows": 0, "skels": 0,
            "soldiers": 0, "arrows": 0, "boss": None}


def capture(first_srv: int, beats: int, origin: str, cid: str) -> list[dict]:
    """One page load served from ``origin``.

    The unlisted dev address rides along in four other fields, so a scrub that
    names its fields still fails here. The page load's own origin also lands in
    the error message, which publishes and has no column of its own to withhold
    it. The page load's own origin is a separate question, and every test below
    asks both.
    """
    srv = first_srv
    records = [{"kind": "hello", "cid": cid, "wall": srv,
                "href": origin + "/crow-archer/", "ua": FULL_UA,
                "dpr": 1, "srv": srv}]
    for i in range(1, beats + 1):
        srv += 1000
        events = []
        if i == 2:
            events = [{"id": 1, "level": "warn", "timestamp": srv, "source": "net",
                       "message": "asset fetch failed from " + DEV_ORIGIN + "/assets/crow.png",
                       "data": {"url": DEV_ORIGIN + "/assets/crow.png"}}]
        records.append({"kind": "beat", "cid": cid, "wall": srv, "perf": i * 1000,
                        "raf": 60, "vis": "visible", "pulse": _pulse(i, i),
                        "events": events, "dropped": 0, "srv": srv})
    srv += 1000
    records.append({"kind": "err", "cid": cid, "wall": srv,
                    "msg": "Uncaught TypeError on " + origin + " while loading "
                           + DEV_ORIGIN + "/src/game.ts",
                    "stack": "TypeError: x is undefined\n    at update ("
                             + DEV_ORIGIN + "/src/game.ts:67:30)",
                    "events": [], "srv": srv})
    srv += 1000
    records.append({"kind": "bye", "cid": cid, "wall": srv, "events": [], "srv": srv})
    return records


@pytest.fixture(scope="module")
def live_run(tmp_path_factory):
    """Run `demo.sh --live DIR build` once, in an isolated copy of the tree."""
    require_tools()
    work = copy_tree(tmp_path_factory.mktemp("live"), NEEDED)
    shutil.copytree(ROOT / "fixtures" / "reference", work / "fixtures" / "reference")

    source_dir = work / "captures"
    # Three files, in the two kinds of name the sink has written. The first holds
    # two page loads, one per origin: a session file is not always a page load,
    # and the two origins the reference treats differently both have to travel
    # through one run. The other two hold one page load each and share one session
    # id, because both page loads opened in the same millisecond.
    write_log(source_dir / "session-2026-09-11T08-00-00-000Z.jsonl",
              capture(1_789_100_000_000, 3, PUBLIC_ORIGIN, CID_PUBLIC)
              + capture(1_789_200_000_000, 2, DEV_PORT_ORIGIN, CID_LOCAL))
    for cid, beats in ((CID_TWIN_A, 9), (CID_TWIN_B, 4)):
        write_log(source_dir / f"{TWIN_SESSION}_{cid}.jsonl",
                  capture(1_789_300_000_000, beats, PUBLIC_ORIGIN, cid))
    # What the last live run left behind, and a store. Neither belongs to this run.
    left_over = capture(1_789_000_000_000, 7, PUBLIC_ORIGIN, "left-over-0001")
    write_log(work / "warehouse" / "live" / "session-2026-09-10T08-00-00-000Z.jsonl", left_over)
    write_store(work / "warehouse" / "store", {"2026-09-10T09-00-00-000Z": left_over})

    run_demo(work, "--live", str(source_dir), "build")
    return work


@contextlib.contextmanager
def warehouse(run: pathlib.Path):
    """Open the run's database with the run as the working directory.

    The curated views wrap `read_parquet('warehouse/raw/**/*.parquet')`, a
    relative path. Reading them from anywhere else re-binds them against
    another warehouse and DuckDB reports the view as altered.
    """
    import duckdb

    previous = os.getcwd()
    os.chdir(run)
    con = duckdb.connect("warehouse/flightdeck.duckdb", read_only=True)
    try:
        yield con
    finally:
        con.close()
        os.chdir(previous)


def test_an_empty_capture_directory_fails_with_a_reason(tmp_path):
    if shutil.which("bash") is None:
        pytest.skip("bash is not on PATH")
    empty = tmp_path / "empty"
    empty.mkdir()
    done = subprocess.run(
        ["bash", str(ROOT / "demo.sh"), "--live", str(empty), "build"],
        capture_output=True, timeout=120,
        encoding="utf-8", errors="replace",
    )
    assert done.returncode != 0
    assert "no *.jsonl under" in done.stderr


def test_every_file_in_the_folder_is_read_and_nothing_else(live_run):
    """Beats per page load. The two that share a session id stay apart."""
    with warehouse(live_run) as con:
        rows = con.execute(
            "SELECT session_id, page_load_seq, beats FROM sessions ORDER BY ALL").fetchall()
    twin = TWIN_SESSION.removeprefix("session-")
    assert rows[:2] == [("2026-09-11T08-00-00-000Z", 1, 3), ("2026-09-11T08-00-00-000Z", 2, 2)]
    # The hash of the cid ranks two that opened together, so the order is open.
    assert [row[:2] for row in rows[2:]] == [(twin, 1), (twin, 2)]
    assert {row[2] for row in rows[2:]} == {9, 4}


def test_the_contract_reconciles_on_a_live_capture(live_run):
    with warehouse(live_run) as con:
        landed, clean, quarantined, reconciles = con.execute(
            "SELECT landed_records, clean_records, quarantined_records, reconciles "
            "FROM contract_reconciliation").fetchone()
    assert reconciles is True
    assert landed == clean + quarantined


def test_no_published_file_carries_the_dev_origin(live_run):
    """DEF-12, pinned. The scrub runs before the pipeline reads the capture."""
    carriers = [p.name for p in sorted((live_run / "warehouse" / "curated").glob("*.parquet"))
                if DEV_ORIGIN.encode() in p.read_bytes()]
    assert carriers == []


def test_no_raw_partition_carries_the_dev_origin(live_run):
    carriers = [str(p) for p in (live_run / "warehouse" / "raw").rglob("*.parquet")
                if DEV_ORIGIN.encode() in p.read_bytes()]
    assert carriers == []


def test_the_full_user_agent_never_lands(live_run):
    with warehouse(live_run) as con:
        agents = [row[0] for row in con.execute("SELECT DISTINCT ua FROM sessions").fetchall()]
    assert agents == ["Chrome"] or agents == ["Edge"], agents


def test_the_recorders_own_client_id_survives(live_run):
    """DEF-09, pinned. A real UUID has to read as text, not as a UUID column."""
    with warehouse(live_run) as con:
        rows = con.execute(
            "SELECT client_id, has_native_client_id FROM sessions "
            "WHERE session_id = '2026-09-11T08-00-00-000Z' ORDER BY hello_srv"
        ).fetchall()
    assert rows == [(page_load_hash(CID_PUBLIC), True), (page_load_hash(CID_LOCAL), True)]


# ---------------------------------------------------------------------------
# The origin. Data on this disk, a reference decision at the boundary.
# ---------------------------------------------------------------------------
def test_the_typed_layer_keeps_the_origin_the_page_came_from(live_run):
    """Derived from href, because the wire format carries no origin field."""
    with warehouse(live_run) as con:
        rows = con.execute(
            "SELECT DISTINCT origin, origin_kind, origin_may_publish FROM sessions "
            "ORDER BY origin DESC").fetchall()
    assert rows == [(PUBLIC_ORIGIN, "public", True),
                    (DEV_PORT_ORIGIN, "local", False)]


def test_the_published_build_keeps_its_origin_on_the_site(live_run):
    """The headline case. A capture from the public build says so in public."""
    import duckdb

    path = (live_run / "warehouse" / "curated" / "session_summary.parquet").as_posix()
    rows = duckdb.connect().execute(
        f"SELECT DISTINCT origin, origin_kind FROM read_parquet('{path}') ORDER BY origin_kind"
    ).fetchall()
    # The withheld page load keeps its class and loses its host.
    assert rows == [(None, "local"), (PUBLIC_ORIGIN, "public")]


def test_no_published_file_carries_a_withheld_origin(live_run):
    """The publish decision, checked on every value a reader can see rather than
    on one column. The capture also puts the withheld origin in an error message,
    which has no column of its own to withhold. Reading values and not bytes, so
    a compressed page cannot hide a match."""
    import duckdb

    con = duckdb.connect()
    carriers = [
        p.name for p in sorted((live_run / "warehouse" / "curated").glob("*.parquet"))
        if con.execute(
            f"SELECT count(*) FROM read_parquet('{p.as_posix()}') AS t "
            "WHERE contains(CAST(t AS VARCHAR), ?)", [DEV_PORT_ORIGIN]).fetchone()[0]
    ]
    assert carriers == []


def test_a_masked_origin_keeps_its_class_in_the_evidence(live_run):
    """Masking removes the host, not the record. The path still reads."""
    with warehouse(live_run) as con:
        messages = [row[0] for row in con.execute("SELECT msg FROM errors").fetchall()]
    assert messages
    assert all(m.endswith("http://masked.invalid/src/game.ts") for m in messages)
