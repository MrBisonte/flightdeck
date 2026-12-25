"""Both stores keep the same promise: a stopped write loses no file.

The Releases store runs against tests/fake_gh.py. No test calls GitHub. One test
runs the fake as a command on PATH. The others call it in this process, because a
new process for each of some hundred calls takes most of a minute.
"""
import json
import os
import pathlib
import sys

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import fake_gh as fake
from recording_store import FolderStore, ReleaseStore, StoreError, month_file

MONTH = month_file("2026-12")


def in_process(*args: str) -> str:
    try:
        return fake.run(list(args))
    except SystemExit as stopped:
        raise StoreError(str(stopped), "") from None


def releases() -> ReleaseStore:
    """The next run opens the store again, so it remembers nothing."""
    return ReleaseStore("owner/name", in_process)


@pytest.fixture
def github(tmp_path, monkeypatch):
    """An empty repository. Returns a function that reads its state."""
    folder = tmp_path / "github"
    folder.mkdir()
    monkeypatch.setenv("FAKE_GH_DIR", str(folder))
    return lambda: json.loads((folder / "state.json").read_text("utf-8"))


@pytest.fixture
def gh_on_path(tmp_path, monkeypatch):
    folder = tmp_path / "bin"
    folder.mkdir()
    if os.name == "nt":
        (folder / "gh.cmd").write_text(f'@"{sys.executable}" "{fake.__file__}" %*\n', "utf-8")
    else:
        (folder / "gh").write_text(
            f'#!/bin/sh\nexec "{sys.executable}" "{fake.__file__}" "$@"\n', "utf-8")
        (folder / "gh").chmod(0o755)
    monkeypatch.setenv("PATH", f"{folder}{os.pathsep}{os.environ['PATH']}")


@pytest.fixture(params=["folder", "releases"])
def new_store(request, tmp_path, github):
    return {"folder": lambda: FolderStore(tmp_path / "store"), "releases": releases}[request.param]


def put(store, name: str, content: str, tmp_path) -> None:
    source = tmp_path / "source"
    source.write_text(content, "utf-8")
    store.read(name, tmp_path / "ignored")
    store.write(name, source)


def get(store, name: str, tmp_path) -> str | None:
    target = tmp_path / "target"
    return target.read_text("utf-8") if store.read(name, target) else None


def test_a_file_reads_back_and_a_second_write_replaces_it(new_store, tmp_path):
    assert get(new_store(), MONTH, tmp_path) is None
    put(new_store(), MONTH, "one", tmp_path)
    put(new_store(), MONTH, "two", tmp_path)
    put(new_store(), "deleted.parquet", "tags", tmp_path)
    assert get(new_store(), MONTH, tmp_path) == "two"
    assert new_store().names() == ["deleted.parquet", MONTH]


def test_a_month_has_its_own_release_through_the_command(
        github, gh_on_path, tmp_path, monkeypatch):
    monkeypatch.setenv("FLIGHT_READ_KEY", "obviously-fake")
    put(ReleaseStore("owner/name"), MONTH, "one", tmp_path)
    put(ReleaseStore("owner/name"), "last_fetch.parquet", "row", tmp_path)
    state = github()
    assert {tag: list(assets) for tag, assets in state["releases"].items()} \
        == {"data-2026-12": [MONTH], "data-index": ["last_fetch.parquet"]}
    assert not any("FLIGHT_READ_KEY" in call for call in state["calls"])


@pytest.mark.parametrize("when", ["before", "after"])
@pytest.mark.parametrize("call", range(1, 5))
def test_a_stopped_write_leaves_a_whole_file_and_the_next_run_continues(
        github, tmp_path, monkeypatch, call, when):
    put(releases(), MONTH, "old", tmp_path)
    done = github()["changes"]

    monkeypatch.setenv("FAKE_GH_FAIL_AT", str(done + call))
    monkeypatch.setenv("FAKE_GH_FAIL_WHEN", when)
    stopped = False
    try:
        put(releases(), MONTH, "new", tmp_path)
    except StoreError:
        stopped = True
    assert stopped == (call <= 3)               # upload, delete, rename
    monkeypatch.delenv("FAKE_GH_FAIL_AT")

    found = get(releases(), MONTH, tmp_path)
    assert found in ("old", "new")
    put(releases(), MONTH, f"{found} and more", tmp_path)
    assert get(releases(), MONTH, tmp_path) == f"{found} and more"
    assert list(github()["releases"]["data-2026-12"]) == [MONTH]


@pytest.mark.parametrize("call", range(1, 5))
def test_a_repair_that_also_stops_loses_nothing(github, tmp_path, monkeypatch, call):
    """The first run stops after it deleted the old file. The staged file is then
    the only copy, and the second run stops at each step of its own."""
    put(releases(), MONTH, "old", tmp_path)
    monkeypatch.setenv("FAKE_GH_FAIL_WHEN", "after")
    for step, content in ((2, "new"), (call, "newer")):
        monkeypatch.setenv("FAKE_GH_FAIL_AT", str(github()["changes"] + step))
        with pytest.raises(StoreError):
            put(releases(), MONTH, content, tmp_path)
    monkeypatch.delenv("FAKE_GH_FAIL_AT")
    assert get(releases(), MONTH, tmp_path) in ("new", "newer")


def test_a_file_that_another_run_replaced_is_not_overwritten(github, tmp_path):
    mine = releases()
    put(mine, MONTH, "old", tmp_path)
    mine.read(MONTH, tmp_path / "read")
    put(releases(), MONTH, "theirs", tmp_path)
    with pytest.raises(StoreError):
        mine.write(MONTH, tmp_path / "read")
    assert get(releases(), MONTH, tmp_path) == "theirs"


def test_an_upload_of_another_run_is_not_taken_for_this_one(github, tmp_path):
    """A `delete` on a computer can upload in the second between this run's upload and
    its next list. Taking that file for ours would confirm recordings nobody stored."""
    put(releases(), MONTH, "old", tmp_path)
    theirs = tmp_path / MONTH.replace(".parquet", ".new.parquet")
    theirs.write_text("theirs", "utf-8")

    def interrupted(*args: str) -> str:
        printed = in_process(*args)
        if args[:2] == ("release", "upload"):
            in_process("release", "upload", "data-2026-12", str(theirs), "--clobber")
        return printed

    with pytest.raises(StoreError, match="same time"):
        put(ReleaseStore("owner/name", interrupted), MONTH, "mine", tmp_path)
    assert get(releases(), MONTH, tmp_path) == "old"


def test_a_missing_gh_is_an_error_with_a_hint(monkeypatch):
    monkeypatch.setenv("PATH", "")
    with pytest.raises(StoreError) as error:
        ReleaseStore("owner/name").names()
    assert "cli.github.com" in error.value.hint
