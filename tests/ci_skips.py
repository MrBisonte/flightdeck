"""In a workflow, a test that skips fails.

A skip is right on a computer without bash or without a build. In a workflow each
tool is there and the build runs first, so a skip there is a check that did not
run, and the run would be green without it.

tests/conftest.py loads the hook below for every test of this folder.
"""
import os

import pytest

#: Read once, at the start. A test sets this variable for the code that it tests.
IN_WORKFLOW = bool(os.environ.get("GITHUB_ACTIONS"))


@pytest.hookimpl(hookwrapper=True)
def pytest_runtest_makereport(item, call):
    report = (yield).get_result()
    # An expected failure also reports as a skip, and it did run.
    if IN_WORKFLOW and report.skipped and not hasattr(report, "wasxfail"):
        reason = report.longrepr[2] if isinstance(report.longrepr, tuple) else report.longrepr
        report.outcome = "failed"
        report.longrepr = f"A test must not skip in a workflow. {reason}"
