"""Who may see the two secrets, and what happens when the copy fails.

A workflow runs on GitHub only, so these tests read the file.
"""
import ast
import pathlib
import re
import sys

import pytest
import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = yaml.safe_load((ROOT / ".github" / "workflows" / "ci.yml").read_text("utf-8"))
JOBS = WORKFLOW["jobs"]
#: YAML 1.1 reads the key `on` as true.
TRIGGERS = WORKFLOW[True]
SECRETS = {"FLIGHT_READ_KEY", "RECORDING_CODE_KEY"}
#: A package whose name on PyPI is not the name of its module.
PACKAGE_OF = {"yaml": "PyYAML"}


def steps_with_secrets() -> list[tuple[str, dict]]:
    return [(name, step) for name, job in JOBS.items() for step in job["steps"]
            if "secrets." in str(step)]


def test_the_copy_runs_every_day_at_five():
    assert TRIGGERS["schedule"] == [{"cron": "0 5 * * *"}]


def test_only_the_copy_step_sees_the_secrets():
    (job, step), = steps_with_secrets()
    assert (job, step["run"]) == ("fetch", "python scripts/recordings.py fetch")
    assert SECRETS <= set(step["env"])
    outside = {k: v for k, v in WORKFLOW.items() if k != "jobs"}
    assert "secrets." not in str(outside)
    assert not any("secrets." in str({k: v for k, v in job.items() if k != "steps"})
                   for job in JOBS.values())


def test_a_pull_request_never_reaches_the_copy():
    condition = JOBS["fetch"]["if"]
    assert "github.ref == 'refs/heads/main'" in condition
    assert "github.event_name == 'schedule'" in condition
    assert "pull_request" not in condition and "push" not in condition
    assert "pull_request_target" not in TRIGGERS


def test_only_the_copy_may_write_contents():
    assert WORKFLOW["permissions"] == {"contents": "read"}
    writers = [name for name, job in JOBS.items()
               if job.get("permissions", {}).get("contents") == "write"]
    assert writers == ["fetch"]


def test_a_failed_copy_still_builds_and_deploys():
    """Without a status function in its condition, a job is skipped when a job it
    needs failed or was skipped, and so is every job after it."""
    assert JOBS["test"]["needs"] == "fetch"
    assert "!cancelled()" in JOBS["test"]["if"]
    assert "!cancelled()" in JOBS["deploy"]["if"]
    assert "needs.test.result == 'success'" in JOBS["deploy"]["if"]
    assert "continue-on-error" not in str(JOBS["fetch"])


def test_the_tests_run_before_the_store_arrives_and_the_site_after():
    """The tests compare a build with the fixtures' numbers."""
    runs = [step.get("run", "") for step in JOBS["test"]["steps"]]

    def position(text: str) -> int:
        return next(i for i, run in enumerate(runs) if text in run)
    assert position("demo.sh check") < position("recordings.py pull warehouse/store") \
        < position("npm run build")


@pytest.mark.parametrize("job, minutes", [
    ("fetch", 30), ("game-schema", 30), ("test", 20), ("deploy", 10)])
def test_a_job_that_waits_for_another_computer_has_a_limit(job, minutes):
    assert JOBS[job]["timeout-minutes"] <= minutes


def test_every_job_has_a_limit():
    assert [name for name, job in JOBS.items() if "timeout-minutes" not in job] == []


def imported_by(script: pathlib.Path, seen: set[pathlib.Path]) -> set[str]:
    """The modules that a script imports and that are no file beside it, through the
    files beside it."""
    seen.add(script)
    names = set()
    for node in ast.walk(ast.parse(script.read_text(encoding="utf-8"))):
        found = ([alias.name for alias in node.names] if isinstance(node, ast.Import)
                 else [node.module] if isinstance(node, ast.ImportFrom) else [])
        for name in (n.split(".")[0] for n in found):
            beside = script.with_name(f"{name}.py")
            if not beside.exists():
                names.add(name)
            elif beside not in seen:
                names |= imported_by(beside, seen)
    return names


def test_the_copy_installs_only_what_it_imports():
    """The job with the secrets runs no package that it does not need, and
    requirements.txt stays the one home of a version."""
    (install,) = [s["run"] for s in JOBS["fetch"]["steps"] if s.get("name") == "Install"]
    assert "-r requirements.txt" not in install and not re.search(r"\d", install)
    installed = set(re.search(r"\^\((.+?)\)", install)[1].split("|"))
    imported = imported_by(ROOT / "scripts" / "recordings.py", set()) - sys.stdlib_module_names
    assert installed == {PACKAGE_OF.get(name, name) for name in imported}
    requirements = (ROOT / "requirements.txt").read_text(encoding="utf-8")
    assert all(re.search(rf"^{name}[=<>]", requirements, re.MULTILINE) for name in installed)


def test_the_preview_is_published_at_the_address_it_was_built_for():
    """A page built for one base path has broken links under another one."""
    (step,) = [s for s in JOBS["test"]["steps"] if "SITE_BASE" in s.get("env", {})]
    published = step["env"]["SITE_BASE"].removeprefix("flightdeck/")
    assert step["run"].rstrip().endswith(f"cp -r web/dist site/dist/{published}")
