"""The same recordings, once from the raw file and once through the store.

Every published relation has to come out equal. What the store withholds by rule is
listed in WITHHELD, column by column, so a loss nobody decided fails here.
"""
import json
import pathlib
import sys

import duckdb
import pytest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import recordings
from helpers import Recording, build_warehouse, write_log
from recording_rows import CodeKey
from recording_rules import Names
from recording_store import FolderStore

KEY = CodeKey("obviously-fake-code-key-" * 2)
#: The game's schema with a boss that the contract does not have yet.
GAME = json.loads((ROOT / "contracts" / "game_schema.json").read_text(encoding="utf-8"))
GAME["enums"]["boss"] = [*GAME["enums"]["boss"], "bone_colossus"]
NAMES = Names.of(GAME)
#: The one fixture that carries a page load id: 286 records from the public build.
FIXTURE = ROOT / "fixtures" / "raw" / "session-2026-09-17T07-32-55-912Z.jsonl"
SYNTHETIC = "session-2026-12-25T01-02-03-456Z.jsonl"
#: Both builds read it from disk, because a build needs one local file.
LOCAL = {"session-2026-09-01T00-00-00-000Z.jsonl": Recording(cid="local-page-load").records}

#: The hash of a hash: the store has no cid, so the typed layer hashes page_load.
IDENTITY = {"client_id"}
#: The columns that rest on msg or stack, which docs/recordings.md withholds.
WITHHELD = {
    "error_report": {"msg", "top_frame", "top_location"},
    "session_context": {"error_messages"},
    "incident_timeline": {"detail"},
    "build_incidents": {"what", "location"},
}


def full_recording() -> list[dict]:
    """Every record kind, a boss, an ability with a kind, and a trace in two sources."""
    recording = Recording(cid="synthetic-page-load", build="0.1.0+5945a17", notice=1)
    trace = recording.event("120 frames", source="trace")
    trace["data"] = {"map": "forest", "worst": "sim", "rows": [
        "sim        0.05ms   max 0.70     0 fill    0 img   0.00Mpx",
        "bodies    12.34ms   max 56.78   10 fill    4 img   1.25Mpx"]}
    ability = recording.event("PICKUP_TAKEN") | {"data": {"kind": "shield"}}
    recording.beat("WEAPON_FIRED", "CROW_KILLED", trace, ability, kills=1)
    recording.beat("SKELETON_KILLED", state="boss_fight", boss="crowking")
    recording.beat("BOSS_DEATH_START", boss="bone_colossus")
    recording.alarm()
    recording.err()
    recording.bye()
    return recording.records


def published(work: pathlib.Path, monkeypatch, files, store_recordings=None):
    """Build and publish in work. Returns the folder of the Parquet and a reader."""
    work.mkdir()
    monkeypatch.chdir(work)
    con = build_warehouse(work, files, store_recordings=store_recordings)
    curated = work / "warehouse" / "curated"
    curated.mkdir()
    con.execute((ROOT / "pipeline" / "25_publish.sql").read_text(encoding="utf-8"))
    actions = con.execute(
        "SELECT srv, e.message, e.data['kind'] ->> '$' FROM "
        "(SELECT srv, unnest(events) AS e FROM clean) WHERE e.data['kind'] IS NOT NULL "
        "ORDER BY ALL").fetchall()
    return curated, actions


@pytest.fixture
def both(tmp_path, monkeypatch):
    originals = {FIXTURE.name: [json.loads(line) for line in
                                FIXTURE.read_text(encoding="utf-8").splitlines()],
                 SYNTHETIC: full_recording()}
    source = tmp_path / "source"
    for name, records in originals.items():
        write_log(source / name, records)
    cids = frozenset(r["cid"] for records in originals.values() for r in records)
    # An import refuses a fixture. This test puts one in the store and nowhere else.
    monkeypatch.setattr(recordings, "fixture_cids", lambda con: set())
    recordings.import_folder(FolderStore(tmp_path / "store"), KEY, source, cids, NAMES)
    return (published(tmp_path / "raw", monkeypatch, LOCAL | originals),
            published(tmp_path / "stored", monkeypatch, LOCAL,
                      (tmp_path / "store" / "recordings-*.parquet").as_posix()))


def content(path: pathlib.Path) -> list[tuple]:
    name, parquet = path.stem, path.as_posix()
    columns = duckdb.execute("SELECT column_name, column_type FROM "
                             "(DESCRIBE SELECT * FROM read_parquet(?))", [parquet]).fetchall()
    # A sum of doubles depends on the order of its rows, in the last digit.
    kept = ", ".join(f'round("{c}", 6)' if dtype == "DOUBLE" else f'CAST("{c}" AS VARCHAR)'
                     for c, dtype in columns if c not in IDENTITY | WITHHELD.get(name, set()))
    return duckdb.execute(f"SELECT {kept} FROM read_parquet(?) ORDER BY ALL", [parquet]).fetchall()


def test_every_published_relation_is_the_same_from_the_store(both):
    (raw, raw_actions), (stored, stored_actions) = both
    names = sorted(path.name for path in raw.glob("*.parquet"))
    assert names == sorted(path.name for path in stored.glob("*.parquet"))
    different = [name for name in names if content(raw / name) != content(stored / name)]
    assert different == []
    # The recordings reach the relations at stake, so equal does not mean empty.
    for name in ("spans", "frame_time_by_span", "fact_run", "fact_boss_encounter", "alarms_by_class"):
        assert content(raw / f"{name}.parquet"), name
    # hero_actions reads the kind of an event from clean.
    assert raw_actions == stored_actions != []
