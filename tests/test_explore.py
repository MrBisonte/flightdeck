"""Explore carries every published table but the ones named here.

The list lives in two places: the COPY statements in pipeline/25_publish.sql and
the front matter of site/src/explore.md. Nine tables reached the first and not
the second before this test existed.

NEW_SITE_ONLY is the exception, and it is a list so that a table nobody thought
about still fails. The pages under web/ read those tables. site/ stays as it is
until the new site replaces it, and this file goes with it.
"""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[1]
NEW_SITE_ONLY = {
    "build_hero_balance", "build_incidents", "build_summary", "fact_stage", "fetch_status",
    "hero_actions", "home_facts", "kill_group_sizes", "kill_group_summary", "refused_by_reason", "run_replay",
    "stage_progress",
}


def test_explore_declares_every_published_table():
    publish = (ROOT / "pipeline" / "25_publish.sql").read_text(encoding="utf-8")
    published = set(re.findall(r"TO 'warehouse/curated/(\w+)\.parquet'", publish))
    page = (ROOT / "site" / "src" / "explore.md").read_text(encoding="utf-8")
    front = page.split("---\n")[1]
    declared = set(re.findall(r"^  (\w+): \./data/curated/\1\.parquet$", front, re.MULTILINE))
    assert published, "no COPY target found"
    assert NEW_SITE_ONLY <= published, "a table left the publish step and not this list"
    assert declared == published - NEW_SITE_ONLY
