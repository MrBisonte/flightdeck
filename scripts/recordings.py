#!/usr/bin/env python3
"""The recordings that players publish: copy them, read them, delete them.

    recordings.py fetch                    copy each closed recording into the store
    recordings.py delete CODE              remove the recording with this code, for good.
                                           A page_load of the store works too
    recordings.py pull DIR                 copy the public store into a folder
    recordings.py import DIR --ids FILE    add page loads of local files, by id

The store is the GitHub Releases of this repository. `--store DIR` takes a local
folder in its place.

    FLIGHT_READ_KEY      the key of the game server. fetch
    RECORDING_CODE_KEY   the key behind code_tag. fetch, delete and import
    FLIGHT_SERVER_URL    another game server. fetch

docs/recordings.md has the format, the rules and the setup.
"""
from __future__ import annotations

import argparse
import collections
import contextlib
import dataclasses
import os
import pathlib
import re
import sys
import tempfile
import time
import traceback
from typing import Callable, Iterable

import duckdb

import check_game_schema
from recording_rows import (CODE_LENGTH, STORE_COLUMNS, CodeKey, PageLoad, RecordingError,
                            Refusal, Refused, SafeRows, session_of)
from recording_rules import Names
from recording_server import Confirmation, Listed, NoAnswer, RecordingServer, ServerError
from recording_store import (DELETED, LAST_FETCH, MONTH_FILE, FolderStore, ReleaseStore, Store,
                             month_file)

SERVER_URL = "https://crow-archer.fly.dev"
REPOSITORY = "MrBisonte/flightdeck"
FIXTURES = pathlib.Path(__file__).resolve().parents[1] / "fixtures" / "raw"

#: A record a second for a whole day is 70 MB, at the 820 bytes a fixture record has.
MAX_BYTES = 200_000_000

DAY_S = 24 * 60 * 60

#: How long a refused recording waits for somebody to look at the reason. Only days on
#: which the job ran count, because each of those runs warns about the recording.
LET_GO_AFTER_S = 25 * DAY_S

#: Two daily runs may fail before the count starts again.
LONGEST_BREAK_S = 3 * DAY_S

#: How many refused recordings the log names.
MAX_NAMED = 20

COLUMNS = ", ".join(STORE_COLUMNS)


class Library:
    """The rows in a store, read and written a month at a time."""

    def __init__(self, con: duckdb.DuckDBPyConnection, store: Store, work: pathlib.Path) -> None:
        self._con, self._store, self._work = con, store, work
        self.read_deleted()

    def read_deleted(self) -> int:
        """Read the deleted codes from the store again. Returns how many there are.

        A delete runs on another computer, at any moment of a fetch.
        """
        self._table(DELETED, "deleted", "code_tag VARCHAR, deleted_at TIMESTAMPTZ")
        return self._con.execute("SELECT count(*) FROM deleted").fetchone()[0]

    def _table(self, name: str, table: str, columns: str) -> None:
        self._con.execute(f"CREATE OR REPLACE TEMP TABLE {table} ({columns})")
        local = self._work / name
        if self._store.read(name, local):
            self._con.execute(f"INSERT INTO {table} SELECT * FROM read_parquet(?)",
                              [local.as_posix()])

    def _write(self, name: str, query: str, params: list) -> None:
        local = self._work / f"{name}.out"
        self._con.execute(f"COPY ({query}) TO '{local.as_posix()}' "
                          "(FORMAT PARQUET, COMPRESSION ZSTD)", params)
        self._store.write(name, local)

    def is_deleted(self, code_tag: str) -> bool:
        return bool(self._con.execute("SELECT count(*) FROM deleted WHERE code_tag = ?",
                                      [code_tag]).fetchone()[0])

    def block(self, code_tag: str, now: float) -> None:
        """Keep a code out of the store from now on. Written before any row goes."""
        if self.is_deleted(code_tag):
            return
        self._con.execute("INSERT INTO deleted VALUES (?, to_timestamp(?))", [code_tag, now])
        self._write(DELETED, "SELECT code_tag, deleted_at FROM deleted ORDER BY deleted_at", [])

    def months(self) -> list[str]:
        return [match[1] for name in self._store.names() if (match := MONTH_FILE.fullmatch(name))]

    def code_tag_of(self, page_load: str) -> str | None:
        """The tag of the code that a stored recording has."""
        for month in self.months():
            self._load(month)
            found = self._con.execute("SELECT any_value(code_tag) FROM stored WHERE page_load = ?",
                                      [page_load]).fetchone()[0]
            if found:
                return found
        return None

    def remove_deleted(self) -> tuple[int, int]:
        """Take the rows of every deleted code out of the store. Returns page loads, rows."""
        if not self._con.execute("SELECT count(*) FROM deleted").fetchone()[0]:
            return 0, 0
        removed = [self._remove_deleted_in(month) for month in self.months()]
        return sum(pages for pages, _ in removed), sum(rows for _, rows in removed)

    def _remove_deleted_in(self, month: str) -> tuple[int, int]:
        self._load(month)
        page_loads, rows = self._con.execute(
            "SELECT count(DISTINCT (session_id, page_load)), count(*) FROM stored "
            "WHERE code_tag IN (SELECT code_tag FROM deleted)").fetchone()
        if rows:
            self._con.execute("DELETE FROM stored "
                              "WHERE code_tag IN (SELECT code_tag FROM deleted)")
            self._save(month)
        return page_loads, rows

    def add_fresh(self, month: str) -> None:
        """Put the rows of `fresh` in a month, in place of what those page loads had.
        A code that was deleted since the fetch started gets no row."""
        self.read_deleted()
        self._load(month)
        self._con.execute("DELETE FROM stored WHERE (session_id, page_load) IN "
                          "(SELECT (session_id, page_load) FROM fresh)")
        self._con.execute(f"INSERT INTO stored SELECT {COLUMNS} FROM fresh "
                          "WHERE left(session_id, 7) = ? "
                          "AND code_tag NOT IN (SELECT code_tag FROM deleted)", [month])
        self._save(month)

    def running_since(self, now: float) -> float:
        """Since when the job has succeeded with no long break. now, on a first run."""
        local = self._work / LAST_FETCH
        if not self._store.read(LAST_FETCH, local):
            return now
        since, last = self._con.execute(
            "SELECT epoch(running_since), epoch(last_success_at) FROM read_parquet(?)",
            [local.as_posix()]).fetchone()
        return since if now - last <= LONGEST_BREAK_S else now

    def record_success(self, now: float, copied: int, refused: int, since: float) -> None:
        self._store.read(LAST_FETCH, self._work / LAST_FETCH)
        self._write(LAST_FETCH, "SELECT to_timestamp(?) AS last_success_at, "
                    "CAST(? AS INTEGER) AS recordings_copied, "
                    "CAST(? AS INTEGER) AS recordings_refused, "
                    "to_timestamp(?) AS running_since", [now, copied, refused, since])

    def _load(self, month: str) -> None:
        self._table(month_file(month), "stored", "session_id VARCHAR, page_load VARCHAR, "
                    "code_tag VARCHAR, line_no INTEGER, wire VARCHAR")

    def _save(self, month: str) -> None:
        self._write(month_file(month), f"SELECT {COLUMNS} FROM stored "
                    "ORDER BY session_id, page_load, line_no", [])


@contextlib.contextmanager
def library(store: Store):
    """A library on a DuckDB in memory, with a folder for the files in transit."""
    with tempfile.TemporaryDirectory(prefix="recordings-") as folder:
        con = duckdb.connect()
        try:
            yield con, Library(con, store, pathlib.Path(folder)), pathlib.Path(folder)
        finally:
            con.close()


# --------------------------------------------------------------------------
# fetch
# --------------------------------------------------------------------------
@dataclasses.dataclass
class FetchReport:
    stored: int = 0
    blocked: int = 0
    changed: int = 0
    lines_left_out: int = 0
    refused: list[tuple[str, Refusal]] = dataclasses.field(default_factory=list)
    #: Refused on 25 days of runs, and now confirmed without a copy.
    let_go: list[tuple[str, Refusal]] = dataclasses.field(default_factory=list)
    unread_fields: set[str] = dataclasses.field(default_factory=set)
    #: A connection or a confirmation that failed. The run is no success then.
    failures: list[ServerError] = dataclasses.field(default_factory=list)


@dataclasses.dataclass(frozen=True)
class Copy:
    """A recording whose bytes the server may delete once they are confirmed."""

    recording: Listed
    sha256: str
    code_tag: str | None = None           # None when the name gives no code
    month: str | None = None              # None when nothing of it is stored
    refusal: Refusal | None = None        # why, unless its code is deleted


class Fetch:
    """One run. A recording is confirmed after the store holds it, never before. One
    that the store must not hold is confirmed for a deleted code, or after 25 days of
    runs that refused it.

    A delete can run during the fetch. The deleted codes are read again before each
    write to the store and before the confirmations, so the delete wins."""

    def __init__(self, server: RecordingServer, key: CodeKey, con, books: Library,
                 work: pathlib.Path, now: float, names: Names) -> None:
        self._now, self.running_since = now, books.running_since(now)
        self._server, self._key, self._books, self._work = server, key, books, work
        self._rows = SafeRows(con, key, names)
        self.report = FetchReport()

    def run(self, max_bytes: int = MAX_BYTES) -> FetchReport:
        waiting = [r for r in self._server.recordings() if r.closed and not r.copied]
        # A delete that stopped half way, or that ran beside an earlier fetch.
        self._books.remove_deleted()
        copies = [copy for r in waiting if (copy := self._try_copy(r, max_bytes))]
        for month in sorted({c.month for c in copies if c.month}):
            self._books.add_fresh(month)
        self._remove_what_a_delete_blocked(copies)
        for copy in copies:
            self._confirm(copy)
        self.report.unread_fields = self._rows.unread_fields
        return self.report

    def _remove_what_a_delete_blocked(self, copies: list[Copy]) -> None:
        """Take out the rows of a code that was deleted while this run wrote them."""
        self._books.read_deleted()
        if any(c.month and self._books.is_deleted(c.code_tag) for c in copies):
            self._books.remove_deleted()

    def _try_copy(self, recording: Listed, max_bytes: int) -> Copy | None:
        try:
            return self._copy_or_let_go(recording, max_bytes)
        except Refused as refused:
            self.report.refused.append((label(recording), refused.reason))
        except NoAnswer as failure:
            self.report.failures.append(failure)
        return None

    def _copy_or_let_go(self, recording: Listed, max_bytes: int) -> Copy:
        try:
            return self._copy(recording, max_bytes)
        except Refused as refused:
            waited = self._now - max(recording.last_write / 1000, self.running_since)
            # A failed download says nothing about the recording itself.
            if waited < LET_GO_AFTER_S or refused.reason is Refusal.NOT_SENT:
                raise
            return Copy(recording, self._server.sha256(recording), refusal=refused.reason)

    def _copy(self, recording: Listed, max_bytes: int) -> Copy:
        page = PageLoad.from_name(recording.name)
        if page is None:
            raise Refused(Refusal.NO_PAGE_LOAD)
        if recording.bytes > max_bytes:
            raise Refused(Refusal.TOO_LARGE)
        local = self._work / "download.jsonl"
        sha256 = self._server.download(recording, local, max_bytes)
        code_tag = self._key.tag(page.code)
        if self._books.is_deleted(code_tag):
            return Copy(recording, sha256, code_tag)
        self._rows.read(local)
        self._rows.require_notice(page)
        self._rows.add(page)
        self.report.lines_left_out += self._rows.lines_left_out(page)
        return Copy(recording, sha256, code_tag, page.month)

    def _confirm(self, copy: Copy) -> None:
        try:
            answer = self._server.confirm(copy.recording, copy.sha256)
        except ServerError as failure:
            self.report.failures.append(failure)
            return
        if answer is Confirmation.CHANGED:
            self.report.changed += 1
        elif copy.refusal:
            self.report.let_go.append((label(copy.recording), copy.refusal))
        elif copy.month is None or self._books.is_deleted(copy.code_tag):
            self.report.blocked += 1
        else:
            self.report.stored += 1


def label(recording: Listed) -> str:
    """What the public log calls a recording."""
    return session_of(recording.name) or "another name"


def fetch(store: Store, server: RecordingServer, key: CodeKey, now: Callable[[], float],
          names: Names, max_bytes: int = MAX_BYTES) -> FetchReport:
    """Copy what is new. Raises, and confirms nothing more, when the store fails."""
    with library(store) as (con, books, work):
        job = Fetch(server, key, con, books, work, now(), names)
        report = job.run(max_bytes)
        if not report.failures:
            books.record_success(now(), report.stored, len(report.refused), job.running_since)
    return report


def describe(report: FetchReport) -> Iterable[str]:
    yield f"copied    {report.stored} recordings"
    if report.changed:
        yield f"changed   {report.changed} got a new record during the copy. The next run replaces them"
    if report.blocked:
        yield f"deleted   {report.blocked} have a deleted code. Confirmed to the server, not stored"
    if report.lines_left_out:
        yield f"left out  {report.lines_left_out} lines that are no record of their page load"
    for reason, count in collections.Counter(r for _, r in report.refused).items():
        yield f"refused   {count} stay on the server: {reason.value}"
    yield from named(report.refused)
    if report.let_go:
        yield (f"let go    {len(report.let_go)} were refused for 25 days. Confirmed to the server, "
               "not stored")
        yield from named(report.let_go)
    # The game writes many keys in `data`, so they get a line of their own. Together,
    # they would push a new field out of the list.
    data_keys = {name for name in report.unread_fields if name.startswith("events.data.")}
    for title, names in (("new field", report.unread_fields - data_keys),
                         ("ignored  ", data_keys)):
        if names:
            yield (f"{title} {', '.join(sorted(names)[:MAX_NAMED])}. "
                   "The pipeline does not read it, so it is not stored")


def named(recordings: list[tuple[str, Refusal]]) -> Iterable[str]:
    for session_id, reason in recordings[:MAX_NAMED]:
        yield f"          {session_id}  {reason.name}"


# --------------------------------------------------------------------------
# delete, import, pull
# --------------------------------------------------------------------------
def delete(store: Store, key: CodeKey, wanted: str, now: Callable[[], float]) -> tuple[int, int]:
    """Remove every page load with this code. Returns page loads and rows.

    wanted is the code a player sends, or the public page_load of one recording. The
    second is for a recording that has to go and that nobody sends a code for.

    The code is blocked first and also when nothing matches, because a recording
    can still wait on the server. Two page loads with one code both go: the
    player asked for the code, and 8 random characters do not repeat by chance.
    """
    public_id = re.fullmatch(r"[0-9a-f]{32}", wanted)
    if not public_id and not re.fullmatch(rf"[0-9A-Za-z-]{{{CODE_LENGTH}}}", wanted):
        raise RecordingError(f"A recording code has {CODE_LENGTH} letters, digits or hyphens.",
                             "Copy it from the notice in the game, or give the page_load of "
                             "the store, 32 hex digits.")
    with library(store) as (_, books, _):
        code_tag = books.code_tag_of(wanted) if public_id else key.tag(wanted)
        if code_tag is None:
            raise RecordingError("The store has no recording with this id. Nothing is blocked.",
                                 "Check the 32 digits, or use the 8 character code.")
        books.block(code_tag, now())
        return books.remove_deleted()


def fixture_cids(con: duckdb.DuckDBPyConnection) -> set[str]:
    """The page loads that the pipeline reads from the fixtures."""
    return {cid for cid, in con.execute(
        "SELECT DISTINCT json ->> '$.cid' FROM read_ndjson_objects(?)",
        [f"{FIXTURES.as_posix()}/*.jsonl"]).fetchall() if cid}


def import_folder(store: Store, key: CodeKey, folder: pathlib.Path,
                  cids: frozenset[str], names: Names) -> tuple[int, int]:
    """Add the records of the named page loads. Returns page loads and rows.

    For recordings older than the notice, which their player approved one by one.
    """
    found: set[str] = set()
    page_loads = rows = 0
    with library(store) as (con, books, _):
        if cids & fixture_cids(con):
            raise RecordingError("One of the ids is in fixtures/raw. Nothing is stored.",
                                 "Take it out of the list. The pipeline reads the fixtures and "
                                 "the store, so it would count that page load twice.")
        safe, months = SafeRows(con, key, names), set()
        for path in sorted(folder.glob("session-*.jsonl")):
            session_id = session_of(path.name)
            if session_id is None:
                continue
            safe.read(path)
            for cid in sorted(cids):
                page = PageLoad(session_id, cid)
                try:
                    rows += safe.add(page)
                except Refused as refused:
                    if refused.reason is Refusal.NO_RECORDS:
                        continue
                    raise
                found.add(cid)
                if books.is_deleted(key.tag(page.code)):
                    raise RecordingError("One of the ids has a deleted code. Nothing is stored.",
                                         "Take it out of the list. A deleted recording stays "
                                         "deleted.")
                months.add(page.month)
                page_loads += 1
        if found != cids:
            raise RecordingError(f"{len(cids - found)} of the {len(cids)} ids are in no file. "
                                 "Nothing is stored.", "Check the folder and the list of ids.")
        for month in sorted(months):
            books.add_fresh(month)
    return page_loads, rows


def pull(store: Store, folder: pathlib.Path) -> int:
    """Copy what a build reads into folder. Returns how many month files there are."""
    target = FolderStore(folder)
    wanted = [n for n in store.names() if MONTH_FILE.fullmatch(n) or n == LAST_FETCH]
    with tempfile.TemporaryDirectory(prefix="recordings-") as work:
        for name in wanted:
            local = pathlib.Path(work) / name
            if store.read(name, local):
                target.write(name, local)
    return sum(name != LAST_FETCH for name in wanted)


# --------------------------------------------------------------------------
# The command line
# --------------------------------------------------------------------------
def warn(message: str) -> None:
    """Print a problem. In a workflow it also shows on the page of the run."""
    print(f"::warning::{message}" if os.environ.get("GITHUB_ACTIONS") else f"WARNING: {message}")


def game_names(read: Callable[[str], object]) -> Names:
    """The names a recording may hold: those of the contract and those of the game's
    schema today. read gives the content of the game's schema, or None when the game
    publishes none.

    A recording is cleaned by these names, so a run that cannot read them stops here,
    before it copies or confirms one.
    """
    try:
        schema = read(check_game_schema.URL)
        if schema is None:
            print("The game publishes no schema. The names come from contracts/ alone.")
        return Names.of(schema)
    except (OSError, ValueError):
        raise RecordingError(
            "The game's schema cannot be read, so no name can be checked. "
            "Nothing is copied or confirmed.",
            f"Open {check_game_schema.URL} and check that it is the schema file. "
            "Then run the job again.") from None


def run_fetch(args, store: Store) -> int:
    server = RecordingServer(os.environ.get("FLIGHT_SERVER_URL") or SERVER_URL,
                             os.environ.get("FLIGHT_READ_KEY", "").strip())
    report = fetch(store, server, code_key(), time.time, game_names(check_game_schema.published))
    print("\n".join(describe(report)))
    if report.refused:
        warn(f"{len(report.refused)} recordings stay on the server and are not in the store.")
    if report.let_go:
        warn(f"{len(report.let_go)} recordings are let go: refused for 25 days. The server deletes "
             "them 30 days after their last write.")
    if report.failures:
        failure = report.failures[0]
        raise ServerError(f"{len(report.failures)} recordings are not done. {failure}",
                          failure.hint)
    return 0


def run_delete(args, store: Store) -> int:
    page_loads, rows = delete(store, code_key(), args.code, time.time)
    if not page_loads:
        print("0 recordings in the store have this code. The code is blocked from now on.\n"
              "Check the code, capitals included. If it is right, the recording was never "
              "copied, or another RECORDING_CODE_KEY wrote the store.")
        return 3
    print(f"Deleted {rows} records of {page_loads} recording{'s' if page_loads > 1 else ''}. "
          "The code is blocked from now on.\n"
          "The site shows it until the next build. To build now: gh workflow run ci.yml")
    return 0


def run_import(args, store: Store) -> int:
    ids = frozenset(args.ids.read_text(encoding="utf-8").split())
    page_loads, rows = import_folder(store, code_key(), args.folder, ids, game_names(check_game_schema.published))
    print(f"Imported {rows} records of {page_loads} page loads.")
    return 0


def run_pull(args, store: Store) -> int:
    months = pull(store, args.folder)
    print(f"Pulled {months} month files." if months else "No recordings are published yet.")
    return 0


def code_key() -> CodeKey:
    return CodeKey(os.environ.get("RECORDING_CODE_KEY", "").strip())


def parse(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--store", type=pathlib.Path, metavar="DIR",
                        help="a local folder instead of the GitHub Releases")
    commands = parser.add_subparsers(required=True)
    commands.add_parser("fetch").set_defaults(run=run_fetch)
    command = commands.add_parser("delete")
    command.add_argument("code")
    command.set_defaults(run=run_delete)
    command = commands.add_parser("pull")
    command.add_argument("folder", type=pathlib.Path)
    command.set_defaults(run=run_pull)
    command = commands.add_parser("import")
    command.add_argument("folder", type=pathlib.Path)
    command.add_argument("--ids", type=pathlib.Path, required=True,
                         help="a file with one page load id per line")
    command.set_defaults(run=run_import)
    return parser.parse_args(argv)


def report_failure(message: str, hint: str) -> int:
    if os.environ.get("GITHUB_ACTIONS"):
        print(f"::error::{message} {hint}")
    print(f"FAIL: {message}\nHint: {hint}", file=sys.stderr)
    return 1


def main(argv: list[str]) -> int:
    args = parse(argv)
    store = (FolderStore(args.store) if args.store
             else ReleaseStore(os.environ.get("GITHUB_REPOSITORY") or REPOSITORY))
    try:
        return args.run(args, store)
    except RecordingError as error:
        return report_failure(str(error), error.hint)
    except Exception as error:
        # The text of an unexpected error can quote a recording or a key. Its type
        # and its place in this code cannot.
        here = pathlib.Path(__file__).parent
        place = [frame for frame in traceback.extract_tb(error.__traceback__)
                 if pathlib.Path(frame.filename).parent == here][-1]
        return report_failure(f"{type(error).__name__} in {pathlib.Path(place.filename).name}, "
                              f"line {place.lineno}.", "This is a defect in the job.")


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
