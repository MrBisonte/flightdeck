"""Helpers for the tests that write a flight log or run demo.sh in a copy of the
repository.

A plain module rather than conftest.py, because pytest advises against
importing a conftest file. pytest puts this directory on sys.path, so a test
imports it by name.
"""
from __future__ import annotations

import hashlib
import json
import pathlib
import shutil
import subprocess

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[1]


def write_log(path: pathlib.Path, records: list[dict]) -> None:
    """Write records the way the sink does: one JSON object per line, LF endings."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="\n") as fh:
        for rec in records:
            fh.write(json.dumps(rec) + "\n")


def write_store(folder: pathlib.Path, sessions: dict[str, list[dict]]) -> None:
    """Write a recording store with these sessions, in the format of
    docs/recordings.md. A session may hold the records of several page loads."""
    import duckdb

    folder.mkdir(parents=True, exist_ok=True)
    con = duckdb.connect()
    con.execute("CREATE TABLE rows (session_id VARCHAR, page_load VARCHAR, code_tag VARCHAR, "
                "line_no INTEGER, wire VARCHAR)")
    for session_id, records in sessions.items():
        con.executemany("INSERT INTO rows VALUES (?, ?, 'tag', ?, ?)", [
            (session_id, page_load_hash(r["cid"]), i,
             json.dumps({**r, "cid": page_load_hash(r["cid"])}))
            for i, r in enumerate(records, 1)])
    for month, in con.execute("SELECT DISTINCT left(session_id, 7) FROM rows").fetchall():
        target = (folder / f"recordings-{month}.parquet").as_posix()
        con.execute(f"COPY (SELECT * FROM rows WHERE left(session_id, 7) = '{month}' "
                    f"ORDER BY session_id, line_no) TO '{target}' (FORMAT PARQUET)")
    con.close()


def require_tools() -> None:
    """Skip, with the reason, when demo.sh cannot run on this machine."""
    for tool in ("duckdb", "bash"):
        if shutil.which(tool) is None:
            pytest.skip(f"{tool} is not on PATH")


def copy_tree(work: pathlib.Path, names: tuple[str, ...]) -> pathlib.Path:
    """Copy the named top level entries of the repository into work."""
    for name in names:
        source, target = ROOT / name, work / name
        if source.is_dir():
            shutil.copytree(source, target)
        else:
            shutil.copy2(source, target)
    (work / "warehouse").mkdir()
    return work


def run_demo(work: pathlib.Path, *args: str) -> str:
    """Run demo.sh in work. A failure fails the test with demo.sh's own output."""
    done = subprocess.run(
        ["bash", "./demo.sh", *args],
        cwd=work, capture_output=True, timeout=600,
        encoding="utf-8", errors="replace",
    )
    assert done.returncode == 0, done.stdout + done.stderr
    return done.stdout


#: The server clock a synthetic recording starts on. After every valid_from in
#: fixtures/reference, so an as-of join always finds a version.
FIRST_SRV = 1_788_000_000_000

def page_load_hash(cid: str) -> str:
    """The client_id the typed layer gives a page load that sent this cid."""
    return hashlib.sha256(cid.encode()).hexdigest()[:32]


#: A session file name as the sink writes it, one file per server process.
SESSION_FILE = "session-2026-09-01T00-00-00-000Z.jsonl"

#: The pipeline files that build the warehouse, in run order.
LAYERS = ("00_raw.sql", "10_typed.sql", "20_curated.sql",
          "21_gold_dimensions.sql", "22_gold_facts.sql",
          "23_gold_metrics.sql", "24_gold_pages.sql")


class Recording:
    """One page load, written record by record on a clock that ticks once a beat.

    A test states only what it is about. Everything else is a valid default, so
    a record breaks exactly the rule the test breaks on purpose.
    """

    def __init__(self, cid: str = "synthetic-0001", srv: int = FIRST_SRV, **hello) -> None:
        self.cid, self.srv, self._event_id = cid, srv, 0
        self.records: list[dict] = []
        self._pulse = {"state": "playing", "mode": "brawl", "map": "forest",
                       "char": "archer", "t": 0.0, "lastTs": 0, "live": True,
                       "held": 0, "hp": 9, "kills": 0, "crows": 0, "skels": 0,
                       "soldiers": 0, "arrows": 0, "boss": None}
        self._add("hello", href="http://localhost/", ua="Chrome", dpr=1, **hello)

    def _add(self, kind: str, **fields) -> dict:
        record = {"kind": kind, "cid": self.cid, "wall": self.srv, **fields, "srv": self.srv}
        self.records.append(record)
        return record

    def event(self, message: str, before_ms: int = 500, source: str = "EventBus") -> dict:
        """One entry of the log ring, before_ms ahead of the beat that drains it."""
        self._event_id += 1
        return {"id": self._event_id, "level": "debug",
                "timestamp": self.srv + 1000 - before_ms, "source": source,
                "message": message, "data": {}}

    def beat(self, *events: str | dict, **pulse) -> dict:
        """One second later: a beat. Pulse values stay as set until changed, and
        the simulation clock advances only where the game's own does."""
        drained = [self.event(e) if isinstance(e, str) else e for e in events]
        self.srv += 1000
        self._pulse.update(pulse)
        if "t" not in pulse and self._pulse["state"] in ("playing", "boss_fight"):
            self._pulse["t"] += 1.0
        return self._add("beat", perf=1000, raf=60, vis="visible",
                         pulse=dict(self._pulse), events=drained)

    def alarm(self, alarm_class: str = "logic-freeze") -> dict:
        self.srv += 1000
        blockers = {"frozen": 0, "charging": False, "dashing": 0, "buried": False,
                    "snipeKeyHeld": False, "snipeKeyName": "Shift", "heldKeys": [],
                    "x": 80, "y": 528, "state": "playing", "char": "archer", "map": "forest"}
        section = {"ms": 0.1, "msMax": 0.5, "fillRect": 0, "drawImage": 0, "fill": 0,
                   "stroke": 0, "px": 0}
        spans = {name: section for name in ("sim", "tiles", "fog", "bodies", "vignette", "hud")}
        return self._add("alarm", **{"class": alarm_class}, perf=1000,
                         pulse=dict(self._pulse), blockers=blockers,
                         trace={"level": "time", "frames": 119, "spans": spans}, events=[])

    def err(self) -> dict:
        self.srv += 1000
        return self._add("err", msg="Error: x", stack="Error: x\n    at update (a.ts:1:2)",
                         events=[])

    def bye(self) -> dict:
        self.srv += 1000
        return self._add("bye", events=[])


def build_warehouse(work: pathlib.Path, files: dict[str, list[dict]],
                    layers: tuple[str, ...] = LAYERS,
                    store_recordings: str | None = None):
    """Run the real pipeline SQL over files, in memory. Returns the connection.

    store_recordings is the glob of a recording store, as demo.sh sets it.

    The SQL reads fixtures/, contracts/ and warehouse/ by relative path, so the
    caller has to make work the current directory first.
    """
    import duckdb

    shutil.copytree(ROOT / "fixtures" / "reference", work / "fixtures" / "reference")
    shutil.copytree(ROOT / "contracts", work / "contracts")
    (work / "warehouse").mkdir()
    for name, records in files.items():
        write_log(work / "source" / name, records)
    con = duckdb.connect()
    con.execute("SET variable raw_glob = 'source/*.jsonl'")
    if store_recordings:
        con.execute(f"SET variable store_recordings = '{store_recordings}'")
    for layer in layers:
        con.execute((ROOT / "pipeline" / layer).read_text(encoding="utf-8"))
    return con
