"""A skip prints its reason. In a workflow it fails."""
import os
import pathlib
import subprocess
import sys

import pytest

TESTS = pathlib.Path(__file__).resolve().parent
SKIPPING = """
import pytest

def test_a_tool_is_missing():
    pytest.skip("this tool is not on PATH")

@pytest.mark.skipif(True, reason="the build is missing")
def test_a_build_is_missing():
    pass

@pytest.mark.xfail(reason="a known defect")
def test_a_known_defect():
    assert False

def test_it_passes():
    pass
"""


def run(folder: pathlib.Path, in_workflow: str) -> subprocess.CompletedProcess:
    """Run pytest on a file that skips, with the hook of this folder and no conftest."""
    (folder / "test_skipping.py").write_text(SKIPPING, encoding="utf-8")
    env = {k: v for k, v in os.environ.items() if k != "GITHUB_ACTIONS"}
    env |= {"PYTHONPATH": str(TESTS), "GITHUB_ACTIONS": in_workflow}
    return subprocess.run(
        [sys.executable, "-m", "pytest", "-p", "ci_skips", "-p", "no:cacheprovider", "-q", "-rs",
         "--rootdir", str(folder), str(folder)],
        cwd=folder, env=env, capture_output=True, encoding="utf-8", errors="replace", timeout=120)


def test_a_skip_passes_on_a_computer_and_prints_its_reason(tmp_path):
    done = run(tmp_path, "")
    assert done.returncode == 0, done.stdout
    assert "1 passed, 2 skipped, 1 xfailed" in done.stdout
    assert "this tool is not on PATH" in done.stdout and "the build is missing" in done.stdout


def test_a_skip_fails_in_a_workflow(tmp_path):
    done = run(tmp_path, "true")
    assert done.returncode == 1, done.stdout
    # A skip in a mark is found before the test runs, and pytest calls that an error.
    assert "1 failed, 1 passed, 1 xfailed, 1 error" in done.stdout
    assert "A test must not skip in a workflow." in done.stdout
    assert "this tool is not on PATH" in done.stdout and "the build is missing" in done.stdout


def test_the_hook_is_loaded_for_this_folder():
    import conftest
    import ci_skips
    assert conftest.pytest_runtest_makereport is ci_skips.pytest_runtest_makereport


def test_the_check_step_prints_the_reason_of_a_skip():
    demo = (TESTS.parent / "demo.sh").read_text(encoding="utf-8")
    assert "python -m pytest tests/ -q -rs" in demo
