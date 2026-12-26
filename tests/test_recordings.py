"""The copy job from the game server to the public store, and the delete by code.

The promise under test: a recording is confirmed only after the store holds it,
so a stop between any two steps loses nothing, and a second run repeats nothing.
"""
import json
import os
import pathlib
import sys

import duckdb
import pytest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import fake_game_server
import recordings
from helpers import FIRST_SRV, SESSION_FILE, Recording, build_warehouse, page_load_hash, write_log
from recording_rows import CodeKey, RecordingError, Refusal
from recording_rules import Names
from recording_server import RecordingServer, ServerError
from recording_store import FolderStore, StoreError
from test_hostile_records import publish, published_text

READ_KEY = "obviously-fake-read-key"
SECRET = "obviously-fake-code-key-" * 2
KEY = CodeKey(SECRET)
NOW = 1_798_000_000.0
DAY = 24 * 60 * 60

CID_A = "aaaaaaaa-a550-468f-836b-729691f60b54"
CID_B = "bbbbbbbb-a550-468f-836b-729691f60b54"
CID_C = "cccccccc-a550-468f-836b-729691f60b54"
#: The names of the contract alone, as when the game publishes no schema.
NAMES = Names.of(None)
GAME_SCHEMA = json.loads((ROOT / "contracts" / "game_schema.json").read_text(encoding="utf-8"))


def name_of(cid: str, day: str = "2026-12-25") -> str:
    return f"session-{day}T01-02-03-456Z_{cid}.jsonl"


def play(cid: str, beats: int = 3, **hello) -> Recording:
    recording = Recording(cid=cid, **{"notice": 1, **hello})
    for i in range(beats):
        recording.beat("CROW_KILLED", kills=i + 1)
    return recording


class Place:
    """One game server, one store, and the job between them."""

    def __init__(self, game, store_dir: pathlib.Path) -> None:
        self.game, self.store_dir = game, store_dir

    def put(self, recording: Recording, name: str | None = None) -> str:
        name = name or name_of(recording.cid)
        write_log(self.game.folder / name, recording.records)
        return name

    def ran_since(self, days_ago: float, last_days_ago: float = 1) -> None:
        """As if the job had run each day from days_ago to last_days_ago."""
        first, last = (NOW - days * DAY for days in (days_ago, last_days_ago))
        with recordings.library(FolderStore(self.store_dir)) as (_, books, _):
            books.record_success(first, 0, 0, first)
            books.record_success(last, 0, 0, first)

    def fetch(self, store=None, **options):
        return recordings.fetch(store or FolderStore(self.store_dir),
                                RecordingServer(self.game.url, READ_KEY), KEY,
                                lambda: NOW, NAMES, **options)

    def delete(self, code: str) -> tuple[int, int]:
        return recordings.delete(FolderStore(self.store_dir), KEY, code, lambda: NOW)

    def rows(self) -> dict[str, int]:
        """How many rows each page load has. Fails when a row is there twice."""
        files = [p.as_posix() for p in self.store_dir.glob("recordings-*.parquet")]
        if not files:
            return {}
        found = duckdb.execute(
            "SELECT page_load, count(*), count(DISTINCT line_no) FROM read_parquet(?) "
            "GROUP BY ALL", [files]).fetchall()
        assert all(rows == distinct for _, rows, distinct in found)
        return {page_load: rows for page_load, rows, _ in found}

    def last_success(self):
        path = self.store_dir / "last_fetch.parquet"
        return duckdb.execute("SELECT epoch(last_success_at), recordings_copied, "
                              "recordings_refused FROM read_parquet(?)",
                              [path.as_posix()]).fetchone() if path.exists() else None


@pytest.fixture
def place(tmp_path):
    (tmp_path / "game").mkdir()
    with fake_game_server.running(tmp_path / "game", READ_KEY) as game:
        yield Place(game, tmp_path / "store")


# --------------------------------------------------------------------------
# Copy
# --------------------------------------------------------------------------
def test_the_first_run_copies_and_the_second_copies_nothing(place):
    place.put(play(CID_A)), place.put(play(CID_B, beats=5))
    assert place.fetch().stored == 2
    assert place.rows() == {page_load_hash(CID_A): 4, page_load_hash(CID_B): 6}
    assert place.game.waiting() == []

    before = (place.store_dir / "recordings-2026-12.parquet").read_bytes()
    assert place.fetch().stored == 0
    assert (place.store_dir / "recordings-2026-12.parquet").read_bytes() == before


def test_a_recording_that_still_gets_records_waits(place):
    place.game.open.add(place.put(play(CID_A)))
    assert place.fetch().stored == 0
    assert place.rows() == {}


def test_a_recording_that_grew_replaces_its_rows(place):
    recording = play(CID_A)
    place.put(recording), place.put(play(CID_B))
    place.fetch()
    recording.beat(kills=4)
    place.put(recording)
    assert place.fetch().stored == 1
    assert place.rows() == {page_load_hash(CID_A): 5, page_load_hash(CID_B): 4}


def test_a_recording_that_grows_during_the_copy_is_copied_again(place):
    recording = play(CID_A)
    name = place.put(recording)

    class GrowingServer(RecordingServer):
        def confirm(self, listed, sha256):
            recording.beat(kills=4)
            place.put(recording)
            return super().confirm(listed, sha256)

    report = recordings.fetch(FolderStore(place.store_dir),
                              GrowingServer(place.game.url, READ_KEY), KEY, lambda: NOW, NAMES)
    assert (report.stored, report.changed, place.game.waiting()) == (0, 1, [name])
    assert place.fetch().stored == 1
    assert place.rows() == {page_load_hash(CID_A): 5}


def test_each_month_has_its_own_file(place):
    place.put(play(CID_A)), place.put(play(CID_B), name_of(CID_B, "2027-01-01"))
    place.fetch()
    assert FolderStore(place.store_dir).names() \
        == ["last_fetch.parquet", "recordings-2026-12.parquet", "recordings-2027-01.parquet"]


def test_two_page_loads_of_one_millisecond_are_kept_apart(place):
    place.put(play(CID_A)), place.put(play(CID_B))
    place.fetch()
    sessions, = duckdb.execute("SELECT count(DISTINCT session_id) FROM read_parquet(?)", [
        (place.store_dir / "recordings-2026-12.parquet").as_posix()]).fetchone()
    assert (sessions, len(place.rows())) == (1, 2)


# --------------------------------------------------------------------------
# A stop between two steps
# --------------------------------------------------------------------------
class StoppingStore(FolderStore):
    """Stops the job at the n-th write, before it or after it."""

    def __init__(self, folder, at: int, when: str) -> None:
        super().__init__(folder)
        self.left, self.when = at, when

    def write(self, name, source):
        self.left -= 1
        if self.left == 0 and self.when == "before":
            raise StoreError("stopped", "")
        super().write(name, source)
        if self.left == 0:
            raise StoreError("stopped", "")


@pytest.mark.parametrize("when", ["before", "after"])
@pytest.mark.parametrize("at", [1, 2, 3])
def test_a_stop_at_any_write_loses_nothing_and_repeats_nothing(place, at, when):
    place.put(play(CID_A)), place.put(play(CID_B), name_of(CID_B, "2027-01-01"))
    with pytest.raises(StoreError):
        place.fetch(StoppingStore(place.store_dir, at, when))
    stored = place.rows()
    for name in set(place.game.confirmed):
        cid = CID_A if CID_A in name else CID_B
        assert page_load_hash(cid) in stored
    place.fetch()
    assert place.rows() == {page_load_hash(CID_A): 4, page_load_hash(CID_B): 4}
    assert place.game.waiting() == []


def test_a_confirmation_that_fails_is_sent_again_and_the_run_is_no_success(place):
    name = place.put(play(CID_A))
    place.put(play(CID_B))
    place.game.broken["POST", name] = "hang up"
    report = place.fetch()
    assert (report.stored, len(report.failures)) == (1, 1)
    assert place.last_success() is None
    place.game.broken.clear()
    assert place.fetch().stored == 1
    assert place.rows() == {page_load_hash(CID_A): 4, page_load_hash(CID_B): 4}
    assert place.last_success() == (NOW, 1, 0)


# --------------------------------------------------------------------------
# One bad recording
# --------------------------------------------------------------------------
def test_a_bad_recording_stays_unconfirmed_and_the_others_go_on(place):
    bad = {
        Refusal.NO_NOTICE: place.put(play("no-notice-0001", notice=None)),
        Refusal.NO_PAGE_LOAD: place.put(play(CID_C), "session-2026-12-25T01-02-03-456Z.jsonl"),
        Refusal.TOO_LARGE: place.put(play("too-large-0001", beats=300)),
        Refusal.NO_RECORDS: place.put(play(CID_C), name_of("other-cid-0001")),
        Refusal.NOT_SENT: place.put(play("cut-short-0001")),
    }
    empty, error = name_of("empty-file-0001"), place.put(play("status-500-0001"))
    (place.game.folder / empty).write_bytes(b"")
    place.game.broken |= {("GET", bad[Refusal.NOT_SENT]): "cut", ("GET", error): 500}
    place.put(play(CID_A)), place.put(play(CID_B))

    report = place.fetch(max_bytes=50_000)
    assert report.stored == 2
    assert {reason for _, reason in report.refused} == set(bad)
    assert sorted(place.game.waiting()) == sorted([*bad.values(), empty, error])
    assert place.rows() == {page_load_hash(CID_A): 4, page_load_hash(CID_B): 4}
    assert place.last_success() == (NOW, 2, 7)


def test_a_recording_larger_than_it_was_listed_is_refused(place, monkeypatch):
    place.put(play(CID_A, beats=300))
    listing = place.game.listing()
    listing["recordings"][0]["bytes"] = 10
    place.game.broken["GET", ""] = json.dumps(listing).encode()
    report = place.fetch(max_bytes=50_000)
    assert [reason for _, reason in report.refused] == [Refusal.TOO_LARGE]


def test_a_hang_up_on_one_download_does_not_stop_the_others(place):
    place.game.broken["GET", place.put(play(CID_A))] = "hang up"
    place.put(play(CID_B))
    report = place.fetch()
    assert (report.stored, len(report.failures)) == (1, 1)


def bad_recordings(place, days_old: float) -> dict[Refusal, str]:
    bad = {
        Refusal.NO_NOTICE: place.put(play("no-notice-0001", notice=None)),
        Refusal.NO_PAGE_LOAD: place.put(play(CID_C), "session-2026-12-25T01-02-03-456Z.jsonl"),
        Refusal.TOO_LARGE: place.put(play("too-large-0001", beats=300)),
        Refusal.NO_RECORDS: place.put(play(CID_C), name_of("other-cid-0001")),
    }
    for name in bad.values():
        os.utime(place.game.folder / name, (NOW - days_old * DAY,) * 2)
    return bad


def test_a_bad_recording_waits_for_25_days(place):
    place.ran_since(100)
    bad = bad_recordings(place, days_old=24.99)
    report = place.fetch(max_bytes=50_000)
    assert ({r for _, r in report.refused}, report.let_go) == (set(bad), [])
    assert sorted(place.game.waiting()) == sorted(bad.values())


def test_after_25_days_a_bad_recording_is_confirmed_and_not_stored(place):
    """The server's own cleanup then removes it, so refused files cannot fill it."""
    place.ran_since(100)
    bad = bad_recordings(place, days_old=25)
    report = place.fetch(max_bytes=50_000)
    assert ({r for _, r in report.let_go}, report.refused) == (set(bad), [])
    assert (place.rows(), place.game.waiting(), report.stored) == ({}, [], 0)


@pytest.mark.parametrize("first, last", [(None, None), (24.9, 1), (100, 4)])
def test_a_first_run_and_an_outage_start_the_25_days_again(place, first, last):
    """Nobody saw a warning about the recording on the days the job did not run."""
    if first:
        place.ran_since(first, last)
    bad = bad_recordings(place, days_old=60)
    report = place.fetch(max_bytes=50_000)
    assert ({r for _, r in report.refused}, report.let_go) == (set(bad), [])
    assert sorted(place.game.waiting()) == sorted(bad.values())


def test_the_days_the_job_ran_add_up(place):
    now = NOW - 30 * DAY
    bad = bad_recordings(place, days_old=60)
    server = RecordingServer(place.game.url, READ_KEY)
    let_go = [len(recordings.fetch(FolderStore(place.store_dir), server, KEY,
                                   lambda: now + day * DAY, NAMES, 50_000).let_go) for day in range(27)]
    assert let_go == [0] * 25 + [len(bad), 0]


def test_an_old_recording_that_is_good_is_stored(place):
    os.utime(place.game.folder / place.put(play(CID_A)), (NOW - 200 * DAY,) * 2)
    assert place.fetch().stored == 1
    assert place.rows() == {page_load_hash(CID_A): 4}


@pytest.mark.parametrize("answer", ["cut", 500])
def test_an_old_recording_that_did_not_arrive_is_never_let_go(place, answer):
    """A failed download says nothing about the recording."""
    place.ran_since(100)
    name = place.put(play(CID_A))
    os.utime(place.game.folder / name, (NOW - 26 * DAY,) * 2)
    place.game.broken["GET", name] = answer
    report = place.fetch()
    assert ([r for _, r in report.refused], report.let_go) == ([Refusal.NOT_SENT], [])
    assert place.game.waiting() == [name]


def test_an_old_recording_that_grew_since_the_list_is_not_let_go(place):
    place.ran_since(100)
    recording = play(CID_A, notice=None)
    name = place.put(recording)
    os.utime(place.game.folder / name, (NOW - 26 * DAY,) * 2)

    class GrowingServer(RecordingServer):
        def sha256(self, listed):
            recording.beat(kills=4)
            place.put(recording)
            return super().sha256(listed)

    report = recordings.fetch(FolderStore(place.store_dir),
                              GrowingServer(place.game.url, READ_KEY), KEY, lambda: NOW, NAMES)
    assert (report.let_go, place.game.waiting()) == ([], [name])


# --------------------------------------------------------------------------
# Delete
# --------------------------------------------------------------------------
def test_a_deleted_recording_goes_and_does_not_come_back(place):
    recording = play(CID_A)
    place.put(recording), place.put(play(CID_B))
    place.fetch()
    assert place.delete(CID_A[:8]) == (1, 4)
    assert place.rows() == {page_load_hash(CID_B): 4}

    recording.beat(kills=4)
    name = place.put(recording)
    report = place.fetch()
    assert (report.stored, report.blocked) == (0, 1)
    assert place.rows() == {page_load_hash(CID_B): 4}
    assert name not in place.game.waiting()       # so the server deletes it after 30 days


def test_a_code_deleted_before_the_copy_is_never_stored(place):
    place.put(play(CID_A))
    assert place.delete(CID_A[:8]) == (0, 0)
    assert place.fetch().blocked == 1
    assert place.rows() == {}


def test_two_recordings_with_one_code_both_go(place):
    place.put(play(CID_A)), place.put(play(CID_A[:8] + "-second-page"))
    place.put(play(CID_B), name_of(CID_B, "2027-01-01"))
    place.fetch()
    assert place.delete(CID_A[:8]) == (2, 8)
    assert place.rows() == {page_load_hash(CID_B): 4}


@pytest.mark.parametrize("at", [1, 2])
def test_a_delete_that_stops_is_finished_by_the_next_fetch(place, at):
    place.put(play(CID_A)), place.put(play(CID_B))
    place.fetch()
    with pytest.raises(StoreError):
        recordings.delete(StoppingStore(place.store_dir, at, "after"), KEY, CID_A[:8],
                          lambda: NOW)
    place.fetch()
    assert place.rows() == {page_load_hash(CID_B): 4}


class DeletingStore(FolderStore):
    """A store in which somebody deletes a code at the n-th write of a fetch, before
    the write or after it."""

    def __init__(self, folder, at: int, when: str, code: str) -> None:
        super().__init__(folder)
        self.left, self.when, self.code = at, when, code

    def _delete(self) -> None:
        recordings.delete(FolderStore(self._folder), KEY, self.code, lambda: NOW)

    def write(self, name, source):
        self.left -= 1
        if self.left == 0 and self.when == "before":
            self._delete()
        super().write(name, source)
        if self.left == 0 and self.when == "after":
            self._delete()


def test_a_delete_during_the_downloads_wins(place):
    place.put(play(CID_A)), place.put(play(CID_B))
    with recordings.library(FolderStore(place.store_dir)) as (con, books, work):
        job = recordings.Fetch(RecordingServer(place.game.url, READ_KEY), KEY, con, books, work,
                               NOW, NAMES)
        assert place.delete(CID_A[:8]) == (0, 0)
        report = job.run()
    assert (report.stored, report.blocked) == (1, 1)
    assert place.rows() == {page_load_hash(CID_B): 4}
    assert place.game.waiting() == []             # so the server deletes it after 30 days


@pytest.mark.parametrize("when", ["before", "after"])
@pytest.mark.parametrize("at", [1, 2])
def test_a_delete_during_the_writes_wins(place, at, when):
    """Two months, so two writes. The deleted code has a row in the first."""
    place.put(play(CID_A)), place.put(play(CID_B), name_of(CID_B, "2027-01-01"))
    report = place.fetch(DeletingStore(place.store_dir, at, when, CID_A[:8]))
    assert (report.stored, report.blocked) == (1, 1)
    assert place.rows() == {page_load_hash(CID_B): 4}
    assert place.game.waiting() == []


def test_the_public_list_of_deleted_codes_holds_no_code(place):
    place.delete(CID_A[:8]), place.delete(CID_A[:8])
    rows = duckdb.execute("SELECT code_tag, epoch(deleted_at) FROM read_parquet(?)", [
        (place.store_dir / "deleted.parquet").as_posix()]).fetchall()
    assert rows == [(KEY.tag(CID_A[:8]), NOW)]


def test_a_recording_goes_by_its_public_id_when_nobody_has_the_code(place):
    """The store keeps no code, and a harmful recording has no player who sends one."""
    place.put(play(CID_A)), place.put(play(CID_B))
    place.fetch()
    assert place.delete(page_load_hash(CID_A)) == (1, 4)
    assert place.rows() == {page_load_hash(CID_B): 4}
    place.put(play(CID_A, beats=5))
    assert place.fetch().blocked == 1
    with pytest.raises(RecordingError, match="no recording with this id"):
        place.delete(page_load_hash(CID_C))


@pytest.mark.parametrize("code", ["", "aaaaaaa", CID_A, "aaaa aaa", "../aaaaa"])
def test_a_code_of_another_shape_is_refused(place, code):
    with pytest.raises(RecordingError):
        place.delete(code)
    assert not place.store_dir.exists()


# --------------------------------------------------------------------------
# Import and pull
# --------------------------------------------------------------------------
def test_an_import_takes_only_the_named_page_loads(place, tmp_path):
    old = "session-2026-09-01T00-00-00-000Z.jsonl"
    write_log(tmp_path / "old" / old,
              play(CID_A, notice=None).records + play(CID_B, notice=None).records)
    store = FolderStore(place.store_dir)
    for _ in range(2):
        assert recordings.import_folder(store, KEY, tmp_path / "old", frozenset({CID_A}), NAMES) == (1, 4)
    assert place.rows() == {page_load_hash(CID_A): 4}


def test_an_import_with_an_unknown_id_stores_nothing(place, tmp_path):
    write_log(tmp_path / "old" / name_of(CID_A), play(CID_A).records)
    with pytest.raises(RecordingError, match="1 of the 2 ids"):
        recordings.import_folder(FolderStore(place.store_dir), KEY, tmp_path / "old",
                                 frozenset({CID_A, CID_B}), NAMES)
    assert place.rows() == {}


def test_an_import_does_not_bring_a_deleted_code_back(place, tmp_path):
    write_log(tmp_path / "old" / name_of(CID_A), play(CID_A).records)
    place.delete(CID_A[:8])
    with pytest.raises(RecordingError, match="deleted code"):
        recordings.import_folder(FolderStore(place.store_dir), KEY, tmp_path / "old",
                                 frozenset({CID_A}), NAMES)


def test_an_import_refuses_what_the_fixtures_already_hold(place):
    """The pipeline reads both, so such a page load would count twice."""
    fixtures = ROOT / "fixtures" / "raw"
    record = json.loads(next(fixtures.glob("session-2026-09-17*")).open(encoding="utf-8").readline())
    with pytest.raises(RecordingError, match="fixtures"):
        recordings.import_folder(FolderStore(place.store_dir), KEY, fixtures,
                                 frozenset({record["cid"]}), NAMES)
    assert place.rows() == {}


def test_a_pull_copies_the_months_and_the_last_fetch(place, tmp_path):
    source, target = FolderStore(place.store_dir), tmp_path / "pulled"
    assert recordings.pull(source, target) == 0
    assert not target.exists()
    place.put(play(CID_A))
    place.fetch(), place.delete(CID_B[:8])
    assert recordings.pull(source, target) == 1
    assert FolderStore(target).names() == ["last_fetch.parquet", "recordings-2026-12.parquet"]


# --------------------------------------------------------------------------
# What a stranger sends
# --------------------------------------------------------------------------
WORD = "JaneDoe-of-Acme-is-a-thief"
FALSE_SCORE = 2147483647


def crafted() -> Recording:
    """A recording with a word in each place that holds a name, and a score that no
    run reaches."""
    recording = Recording(cid=CID_A, notice=1, srv=FIRST_SRV + 100_000)
    recording.beat("CROW_KILLED", kills=1, map=WORD, char=WORD, state="playing")
    for _ in range(3):
        tagged = recording.event("x", source=WORD) | {"level": WORD, "code": WORD,
                                                      "data": {"kind": WORD}}
        recording.beat(tagged, recording.event(WORD), kills=FALSE_SCORE, boss=WORD, mode=WORD)
    alarm = recording.alarm(WORD)
    alarm["blockers"] |= {"heldKeys": [WORD], "snipeKeyName": WORD, "state": WORD}
    alarm["trace"] |= {"level": WORD, "spans": {WORD: alarm["trace"]["spans"]["sim"]}}
    recording.records.append({**recording.records[1], "kind": WORD, "vis": WORD})
    recording.bye()
    return recording


def test_the_words_and_the_score_of_a_stranger_reach_no_public_file(place, tmp_path, monkeypatch):
    place.put(crafted())
    assert place.fetch().stored == 1
    stored = duckdb.execute("SELECT wire FROM read_parquet(?)", [
        (place.store_dir / "recordings-2026-12.parquet").as_posix()]).fetchall()
    assert len(stored) == len(crafted().records)

    monkeypatch.chdir(tmp_path)
    con = build_warehouse(tmp_path, {SESSION_FILE: play("local-page-load").records},
                          store_recordings=(place.store_dir / "recordings-*.parquet").as_posix())
    published = published_text(con, publish(con))
    public = {"the store": "\n".join(wire for wire, in stored), **published}
    assert [name for name, text in public.items()
            if "JaneDoe" in text or str(FALSE_SCORE) in text] == []
    # The record stays, and the pipeline flags what the copy withheld.
    assert ("map", "withheld") in con.execute("SELECT field, value FROM unknown_values").fetchall()
    assert con.execute("SELECT reconciles FROM contract_reconciliation").fetchone() == (True,)


def test_the_game_schema_is_read_before_a_recording_is_confirmed(place, command, monkeypatch):
    def offline(url):
        raise OSError("no network")
    name = place.put(play(CID_A))
    for answer in (offline, lambda url: {"enums": {}}, lambda url: "<html>"):
        monkeypatch.setattr(recordings.check_game_schema, "published", answer)
        code, text = command("fetch")
        assert (code, "The game's schema cannot be read" in text) == (1, True), text
        assert (place.rows(), place.game.waiting()) == ({}, [name])


def test_a_game_that_publishes_no_schema_leaves_the_names_of_the_contract(place, command, monkeypatch):
    monkeypatch.setattr(recordings.check_game_schema, "published", lambda url: None)
    place.put(play(CID_A))
    code, text = command("fetch")
    assert (code, "The game publishes no schema" in text, "copied    1" in text) == (0, True, True)


# --------------------------------------------------------------------------
# The command line, and what its log shows
# --------------------------------------------------------------------------
@pytest.fixture
def command(place, monkeypatch, capsys):
    monkeypatch.setenv("FLIGHT_READ_KEY", READ_KEY + "\n")
    monkeypatch.setenv("RECORDING_CODE_KEY", SECRET)
    monkeypatch.setenv("FLIGHT_SERVER_URL", place.game.url)
    # These tests read the text for a terminal, also when they run in a workflow.
    monkeypatch.delenv("GITHUB_ACTIONS", raising=False)
    # No test asks the network. The game's schema is the copy in contracts/.
    monkeypatch.setattr(recordings.check_game_schema, "published", lambda url: GAME_SCHEMA)

    def _run(*args: str) -> tuple[int, str]:
        code = recordings.main(["--store", str(place.store_dir), *args])
        printed = capsys.readouterr()
        text = printed.out + printed.err
        for secret in (READ_KEY, SECRET, CID_A, CID_A[:8], CID_B, CID_B[:8], "Traceback"):
            assert secret not in text
        return code, text
    return _run


def test_the_commands_say_what_they_did(place, command):
    place.put(play(CID_A)), place.put(play(CID_B, notice=None))
    code, text = command("fetch")
    assert code == 0
    assert "copied    1 recordings" in text
    assert "2026-12-25T01-02-03-456Z  NO_NOTICE" in text
    assert "WARNING: 1 recordings stay on the server" in text
    code, text = command("delete", CID_A[:8])
    assert (code, "Deleted 4 records of 1 recording." in text) == (0, True)
    code, text = command("delete", CID_A[:8])
    assert (code, "0 recordings in the store have this code" in text) == (3, True)


def test_the_run_says_how_many_recordings_it_let_go(place, command, monkeypatch):
    name = place.put(play(CID_B, notice=None))
    os.utime(place.game.folder / name, (1_700_000_000,) * 2)
    monkeypatch.setattr(recordings.time, "time", lambda: NOW)
    place.ran_since(100)
    code, text = command("fetch")
    assert code == 0
    assert "let go    1 were refused for 25 days" in text
    assert "WARNING: 1 recordings are let go" in text


def test_the_log_counts_the_new_fields_and_never_names_one():
    """The log of the job is public, and a sender chooses the names."""
    report = recordings.FetchReport(unread_fields={
        "Jane-Doe", "pulse.Jane-Doe", "pulse.stamina", "events.data.Jane-Doe"})
    text = "\n".join(recordings.describe(report))
    assert "1 in events.data, 2 in pulse, 1 in the record" in text
    assert "Jane" not in text and "stamina" not in text


@pytest.mark.parametrize("variable, value, expected", [
    ("FLIGHT_READ_KEY", "", "FLIGHT_READ_KEY is not set"),
    ("FLIGHT_READ_KEY", "wrong", "refused FLIGHT_READ_KEY (401)"),
    ("RECORDING_CODE_KEY", "", "RECORDING_CODE_KEY is missing"),
    ("FLIGHT_SERVER_URL", "http://127.0.0.1:9", "did not answer"),
    ("FLIGHT_SERVER_URL", "http://example.com", "not https"),
])
def test_a_setting_that_is_wrong_is_named(place, command, monkeypatch, variable, value, expected):
    place.put(play(CID_A))
    monkeypatch.setenv(variable, value)
    code, text = command("fetch")
    assert (code, expected in text) == (1, True), text
    assert place.rows() == {}


@pytest.mark.parametrize("answer, expected", [
    (503, "(503)"), (404, "answered 404"), (302, "answered 302"),
    (b"<html>", "did not answer with a list"), (b"[]", "did not answer with a list")])
def test_a_server_that_gives_no_list_is_an_error(place, command, answer, expected):
    place.game.broken["GET", ""] = answer
    code, text = command("fetch")
    assert (code, expected in text) == (1, True), text
    # The key must not follow a redirect.
    assert place.game.requests == [("GET", "/__flight/recordings")]


def test_a_row_with_a_hostile_name_is_not_asked_for(place):
    place.game.broken["GET", ""] = json.dumps({"recordings": [
        {"name": name, "bytes": 1, "lastWrite": 1, "closed": True, "copied": False}
        for name in ("../../etc/passwd", "session-a.jsonl/../x", 7, "session-a\r\nX: 1.jsonl")]
        + [7, None, {}]}).encode()
    assert place.fetch().stored == 0
    assert len(place.game.requests) == 1


def test_an_unexpected_error_shows_its_type_and_not_its_text(place, command, monkeypatch):
    def explode(*args, **kwargs):
        raise ValueError(f"cannot read {CID_A} with {READ_KEY}")
    monkeypatch.setattr(recordings, "fetch", explode)
    code, text = command("fetch")
    assert code == 1
    assert "ValueError in recordings.py, line" in text


def test_a_workflow_run_shows_the_problem_on_its_page(place, command, monkeypatch):
    monkeypatch.setenv("GITHUB_ACTIONS", "true")
    place.put(play(CID_B, notice=None))
    assert "::warning::1 recordings stay" in command("fetch")[1]
    monkeypatch.setenv("FLIGHT_READ_KEY", "")
    assert "::error::FLIGHT_READ_KEY is not set" in command("fetch")[1]
