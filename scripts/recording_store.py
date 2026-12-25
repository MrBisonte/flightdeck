"""Where the published recordings live, and how a file there is replaced.

    recordings-YYYY-MM.parquet   one row per record, one file per month
    deleted.parquet              code_tag, deleted_at. One row per deleted code
    last_fetch.parquet           one row about the last fetch that succeeded

A Store holds files by name and knows nothing of what is in them. There are two:
a folder, and the Releases of a GitHub repository.
"""
from __future__ import annotations

import dataclasses
import hashlib
import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
from typing import Callable, Protocol

from recording_rows import RecordingError

DELETED = "deleted.parquet"
LAST_FETCH = "last_fetch.parquet"
MONTH_FILE = re.compile(r"recordings-(\d{4}-\d{2})\.parquet")

#: The secrets of the fetch. `gh` needs neither.
SECRETS = ("FLIGHT_READ_KEY", "RECORDING_CODE_KEY")


def month_file(month: str) -> str:
    return f"recordings-{month}.parquet"


class StoreError(RecordingError):
    """The store did not read or did not write."""


def run_gh(*args: str) -> str:
    """Run the `gh` command. Returns what it prints."""
    program = shutil.which("gh")
    if program is None:
        raise StoreError("The gh command is not on PATH.",
                         "Install it from https://cli.github.com, or use --store DIR.")
    done = subprocess.run([program, *args], capture_output=True, encoding="utf-8",
                          errors="replace",
                          env={k: v for k, v in os.environ.items() if k not in SECRETS})
    if done.returncode != 0:
        reason = (done.stderr.strip().splitlines() or ["no message"])[0]
        raise StoreError(f"gh {args[0]} {args[1]} failed: {reason}",
                         "Check `gh auth status` and the permission to write contents. "
                         "Then run the same command again.")
    return done.stdout


class Store(Protocol):
    """Named files. A write replaces the version that the last read of it saw."""

    def names(self) -> list[str]:
        """The files that are there, in order."""

    def read(self, name: str, target: pathlib.Path) -> bool:
        """Copy a file to target. False, and no target, when there is none."""

    def write(self, name: str, source: pathlib.Path) -> None:
        """Replace a file. A crash leaves the old one or the new one, whole."""


class FolderStore:
    """The files in one local folder."""

    def __init__(self, folder: pathlib.Path) -> None:
        self._folder = folder

    def names(self) -> list[str]:
        return sorted(path.name for path in self._folder.glob("*.parquet"))

    def read(self, name: str, target: pathlib.Path) -> bool:
        source = self._folder / name
        if not source.exists():
            return False
        shutil.copyfile(source, target)
        return True

    def write(self, name: str, source: pathlib.Path) -> None:
        self._folder.mkdir(parents=True, exist_ok=True)
        staged = self._folder / f"{name}.new"
        shutil.copyfile(source, staged)
        os.replace(staged, self._folder / name)


@dataclasses.dataclass(frozen=True)
class Asset:
    """One file of a release, as GitHub lists it."""

    id: int
    digest: str | None            # sha256:<hex>, of the bytes GitHub holds


class ReleaseStore:
    """The files as assets of GitHub Releases, through the `gh` command.

    A month is the release `data-YYYY-MM`. The two small files are in `data-index`.

    `gh release upload --clobber` deletes the old asset and then uploads. A crash
    between the two would lose a month that the game server may have deleted
    already. So a write goes in three steps, and a reader finds a whole file
    after each of them:

        1. upload the new file under a second name
        2. delete the old asset, by the id that the last read saw
        3. rename the new one

    Two runs share the second name. So step 2 waits until GitHub lists the bytes of
    this run under it.

    Step 2 names an id, not a file, so it fails when another run replaced the
    asset in the meantime. Nothing is confirmed to the server then, and the next
    run starts from what that other run wrote.
    """

    def __init__(self, repository: str, gh: Callable[..., str] = run_gh) -> None:
        self._repository, self._gh = repository, gh
        self._seen: dict[str, int | None] = {}

    def names(self) -> list[str]:
        found = {name.replace(".new.parquet", ".parquet")
                 for assets in self._releases().values() for name in assets}
        return sorted(found)

    def read(self, name: str, target: pathlib.Path) -> bool:
        assets = self._releases().get(self._tag(name), {})
        # Without the plain name, a write stopped between its steps 2 and 3.
        present = next((n for n in (name, self._staged(name)) if n in assets), None)
        self._seen[name] = assets[name].id if name in assets else None
        if present is None:
            return False
        self._gh("release", "download", self._tag(name), "--repo", self._repository,
                 "--pattern", present, "--output", str(target), "--clobber")
        return True

    def write(self, name: str, source: pathlib.Path) -> None:
        tag, staged = self._tag(name), self._staged(name)
        releases = self._releases()
        if tag not in releases:
            self._gh("release", "create", tag, "--repo", self._repository, "--title", tag,
                     "--notes", "Recordings from the game server, made safe to publish. "
                                "docs/recordings.md says what is in them.", "--latest=false")
        assets = releases.get(tag, {})
        if staged in assets and name not in assets:
            # The staged file is the only copy, and the upload below would delete it.
            self._rename(assets[staged].id, name)
            self._seen[name] = assets[staged].id
        with tempfile.TemporaryDirectory() as folder:
            renamed = pathlib.Path(folder) / staged
            shutil.copyfile(source, renamed)
            self._gh("release", "upload", tag, str(renamed), "--repo", self._repository,
                     "--clobber")
        uploaded = self._releases().get(tag, {}).get(staged)
        if uploaded is None:
            raise StoreError(f"GitHub does not list {staged} after its upload.",
                             "Run the job again. The old file is still in place.")
        if uploaded.digest != f"sha256:{hashlib.sha256(source.read_bytes()).hexdigest()}":
            raise StoreError(f"Another run wrote {name} at the same time.",
                             "Run the job again. The old file is still in place.")
        if self._seen.get(name) is not None:
            self._api("DELETE", f"releases/assets/{self._seen[name]}")
        self._rename(uploaded.id, name)
        self._seen[name] = uploaded.id

    @staticmethod
    def _tag(name: str) -> str:
        month = MONTH_FILE.fullmatch(name)
        return f"data-{month[1]}" if month else "data-index"

    @staticmethod
    def _staged(name: str) -> str:
        return name.replace(".parquet", ".new.parquet")

    def _releases(self) -> dict[str, dict[str, Asset]]:
        """Each whole asset, by release tag and asset name."""
        pages = json.loads(self._gh("api", "--paginate", "--slurp",
                                    f"repos/{self._repository}/releases?per_page=100"))
        return {release["tag_name"]: {asset["name"]: Asset(asset["id"], asset.get("digest"))
                                      for asset in release["assets"]
                                      if asset["state"] == "uploaded"
                                      and asset["name"].endswith(".parquet")}
                for page in pages for release in page
                if release["tag_name"].startswith("data-")}

    def _rename(self, asset: int, name: str) -> None:
        self._api("PATCH", f"releases/assets/{asset}", "-f", f"name={name}")

    def _api(self, method: str, path: str, *fields: str) -> None:
        self._gh("api", "--method", method, f"repos/{self._repository}/{path}", *fields)
