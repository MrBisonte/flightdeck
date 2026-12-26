"""Fixtures more than one test file uses. Plain helpers live in helpers.py."""
import pytest

from ci_skips import pytest_runtest_makereport  # noqa: F401, pytest finds the hook by its name
from helpers import SESSION_FILE, Recording, build_warehouse


@pytest.fixture
def warehouse_of(tmp_path, monkeypatch):
    """Build every layer, in memory, from recordings that share one file."""
    def _build(*recordings: Recording):
        records = [r for recording in recordings for r in recording.records]
        monkeypatch.chdir(tmp_path)
        return build_warehouse(tmp_path, {SESSION_FILE: records})
    return _build
