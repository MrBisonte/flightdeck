"""Who may see the two secrets, and what happens when the copy fails.

A workflow runs on GitHub only, so these tests read the file.
"""
import pathlib

import pytest
import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = yaml.safe_load((ROOT / ".github" / "workflows" / "ci.yml").read_text("utf-8"))
JOBS = WORKFLOW["jobs"]
#: YAML 1.1 reads the key `on` as true.
TRIGGERS = WORKFLOW[True]
SECRETS = {"FLIGHT_READ_KEY", "RECORDING_CODE_KEY"}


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


@pytest.mark.parametrize("job", ["fetch", "game-schema"])
def test_a_job_that_waits_for_another_computer_has_a_limit(job):
    assert JOBS[job]["timeout-minutes"] <= 30


def test_the_preview_is_published_at_the_address_it_was_built_for():
    """A page built for one base path has broken links under another one."""
    (step,) = [s for s in JOBS["test"]["steps"] if "SITE_BASE" in s.get("env", {})]
    published = step["env"]["SITE_BASE"].removeprefix("flightdeck/")
    assert step["run"].rstrip().endswith(f"cp -r web/dist site/dist/{published}")
