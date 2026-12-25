"""The optional wire fields and the one-file-per-page-load names.

Recordings made before either existed must still load, so each test has an old
half and a new half.
"""
import pytest

from helpers import SESSION_FILE, Recording, build_warehouse, page_load_hash

CID = "06c7a45a-a550-468f-836b-729691f60b54"


@pytest.fixture
def typed(tmp_path, monkeypatch):
    def _build(files):
        monkeypatch.chdir(tmp_path)
        return build_warehouse(tmp_path, files, ("00_raw.sql", "10_typed.sql"))
    return _build


def test_hello_carries_the_build_and_the_notice(typed):
    con = typed({SESSION_FILE: Recording(build="0.1.0+5945a17", notice=1).records})
    assert con.execute("SELECT build, notice FROM sessions").fetchall() == [("0.1.0+5945a17", 1)]


def test_a_recording_without_them_reads_null(typed):
    con = typed({SESSION_FILE: Recording().records})
    assert con.execute("SELECT build, notice FROM sessions").fetchall() == [(None, None)]


def test_a_notice_that_is_no_number_does_not_stop_the_load(typed):
    """Anyone can post to the public server. One bad value is one NULL."""
    con = typed({SESSION_FILE: Recording(notice="abc").records})
    assert con.execute("SELECT notice FROM sessions").fetchall() == [(None,)]


def test_the_session_id_is_the_time_in_either_file_name(typed):
    old, new = Recording(cid="old-page-load"), Recording(cid=CID, srv=1_788_100_000_000)
    con = typed({
        "session-2026-09-01T00-00-00-000Z.jsonl": old.records,
        f"session-2026-12-25T01-02-03-456Z_{CID}.jsonl": new.records,
    })
    rows = con.execute("SELECT session_id, client_id FROM sessions ORDER BY 1").fetchall()
    assert rows == [("2026-09-01T00-00-00-000Z", page_load_hash("old-page-load")),
                    ("2026-12-25T01-02-03-456Z", page_load_hash(CID))]


def test_two_page_loads_that_opened_in_one_millisecond_stay_two(typed):
    """Their files share the time, so they share a session_id. The cid does not."""
    other = "7b1d4e02-6a35-4c19-9e28-1f3b5d7c9a06"
    con = typed({f"session-2026-12-25T01-02-03-456Z_{cid}.jsonl": Recording(cid=cid).records
                 for cid in (CID, other)})
    rows = con.execute("SELECT client_id, page_load_seq FROM sessions").fetchall()
    assert {client for client, _ in rows} == {page_load_hash(CID), page_load_hash(other)}
    assert {seq for _, seq in rows} == {1, 2}
