"""The run chart of the old Game page draws one bar for each run.

The chart puts a run on the axis by its label, so two runs with one label become
one bar with their times added up. This file goes with site/.
"""
import pathlib
import re

from helpers import Recording, build_warehouse

PAGE = pathlib.Path(__file__).resolve().parents[1] / "site" / "src" / "game.md"


def test_two_recordings_do_not_share_a_run_label(tmp_path, monkeypatch):
    query = re.search(r"```sql echo id=runs\n(.*?)```", PAGE.read_text(encoding="utf-8"), re.DOTALL)[1]
    first, second = Recording("synthetic-0001"), Recording("synthetic-0002")
    for recording in (first, second):
        recording.beat()
        recording.beat()
    monkeypatch.chdir(tmp_path)
    con = build_warehouse(tmp_path, {
        "session-2026-09-01T00-00-00-000Z.jsonl": first.records,
        "session-2026-09-01T00-05-00-000Z.jsonl": second.records,
    })
    assert con.execute(f"SELECT count(*), count(DISTINCT run) FROM ({query})").fetchone() == (2, 2)
