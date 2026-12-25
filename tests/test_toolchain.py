"""One DuckDB version builds the warehouse and reads it.

The CLI runs the pipeline and the Python package runs the tests, the load and
the export. Two versions once disagreed: CI ran 1.5.1 for the first and an
unpinned 2.0.1 for the second.
"""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")


def test_the_cli_and_the_python_package_are_one_pinned_version():
    requirements = (ROOT / "requirements.txt").read_text(encoding="utf-8")
    package = re.search(r"^duckdb==(\S+)$", requirements, re.MULTILINE)
    cli = re.search(r'DUCKDB_VERSION: "([^"]+)"', WORKFLOW)
    assert package, "requirements.txt does not pin duckdb"
    assert cli, "ci.yml does not pin the DuckDB CLI"
    assert package.group(1) == cli.group(1)


def test_ci_downloads_the_asset_name_2_x_publishes():
    """1.x published duckdb_cli-linux-amd64.zip. 2.x publishes a tar.gz."""
    assert "duckdb-cli-linux-amd64.tar.gz" in WORKFLOW
    assert "duckdb_cli-" not in WORKFLOW
