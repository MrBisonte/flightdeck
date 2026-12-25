"""A build that reads the recording store beside the fixtures.

Two promises. Without a store, nothing changes and nothing needs the network. With
one, its page loads go through every layer like the fixtures do.
"""
import pytest

from helpers import (SESSION_FILE, Recording, build_warehouse, copy_tree, require_tools,
                     run_demo, write_store)

STORED = "2026-12-25T01-02-03-456Z"


def played(cid: str) -> list[dict]:
    recording = Recording(cid=cid, build="0.1.0+5945a17", notice=1)
    recording.beat("CROW_KILLED", kills=1)
    recording.beat()
    return recording.records


@pytest.fixture
def built_with_store(tmp_path, monkeypatch):
    """The fixtures are one local file here, and the store holds two page loads
    that opened in the same millisecond."""
    monkeypatch.chdir(tmp_path)
    write_store(tmp_path / "store", {STORED: played("stored-0001") + played("stored-0002")})
    return build_warehouse(tmp_path, {SESSION_FILE: played("local-0001")},
                           store_recordings="store/recordings-*.parquet")


def test_a_build_reads_the_store_beside_the_local_files(built_with_store):
    rows = built_with_store.execute(
        "SELECT session_id, page_load_seq, kill_events FROM fact_run ORDER BY ALL").fetchall()
    assert rows == [(SESSION_FILE[len("session-"):-len(".jsonl")], 1, 1),
                    (STORED, 1, 1), (STORED, 2, 1)]
    assert built_with_store.execute(
        "SELECT landed_records, reconciles FROM contract_reconciliation").fetchone() == (9, True)


def test_a_build_without_a_store_says_that_no_copy_ever_ran(warehouse_of):
    con = warehouse_of(Recording())
    assert con.execute("SELECT * FROM fetch_status").fetchall() == [(None, None, None)]
    assert con.execute("SELECT count(*) FROM stored_lines").fetchone() == (0,)


def test_demo_finds_the_store_and_the_last_success(tmp_path):
    import duckdb

    require_tools()
    work = copy_tree(tmp_path, ("pipeline", "contracts", "fixtures", "demo.sh"))
    assert "source: committed fixtures\n" in run_demo(work, "raw")

    write_store(work / "warehouse" / "store", {STORED: played("stored-0001")})
    duckdb.execute("COPY (SELECT to_timestamp(1798000000) AS last_success_at, "
                   "3 AS recordings_copied, 1 AS recordings_refused) "
                   f"TO '{(work / 'warehouse/store/last_fetch.parquet').as_posix()}'")
    assert "plus the recording store in warehouse/store" in run_demo(work, "raw")
    con = duckdb.connect((work / "warehouse" / "flightdeck.duckdb").as_posix(), read_only=True)
    assert con.execute("SELECT epoch(last_success_at), recordings_copied, recordings_refused "
                       "FROM fetch_status").fetchall() == [(1798000000.0, 3, 1)]
    con.close()
    landed = duckdb.execute(
        "SELECT count(*), count(*) FILTER (session_id = ?) FROM read_parquet(?)",
        [STORED, (work / "warehouse/raw/**/*.parquet").as_posix()]).fetchone()
    assert landed == (1546 + 3, 3)
