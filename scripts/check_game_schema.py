#!/usr/bin/env python3
"""Compare the game's published lists with the copy in contracts/.

The game generates schema/flight-log.json from its own source. The pipeline reads
contracts/game_schema.json. A value the game has and the copy does not have shows
up as an unknown value in the warehouse. This check names it before that.

    python scripts/check_game_schema.py [--url URL]

Exit code 0: the two agree, or the game has published no file yet.
Exit code 1: they differ, or the file cannot be read. The output says which.
"""
from __future__ import annotations

import argparse
import json
import pathlib
import sys
import urllib.error
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[1]
CONTRACT = ROOT / "contracts" / "game_schema.json"
URL = "https://raw.githubusercontent.com/MrBisonte/crow-archer/master/schema/flight-log.json"
MAX_BYTES = 1_000_000


def differences(ours: dict, theirs: dict) -> list[str]:
    """One line per value that only one side has. The order of a list is no difference."""
    found = []
    if ours["schemaVersion"] != theirs["schemaVersion"]:
        found.append(f"schemaVersion: the contract has {ours['schemaVersion']!r}, "
                     f"the game has {theirs['schemaVersion']!r}")
    mine, game = ours["enums"], theirs["enums"]
    for name in sorted({*mine, *game}):
        contract_values, game_values = mine.get(name, []), game.get(name, [])
        found += [f"{name}: only the game has {value!r}"
                  for value in game_values if value not in contract_values]
        found += [f"{name}: only the contract has {value!r}"
                  for value in contract_values if value not in game_values]
    return found


def published(url: str) -> dict | None:
    """The game's file, or None when it is not published yet."""
    try:
        with urllib.request.urlopen(url, timeout=30) as answer:
            return json.loads(answer.read(MAX_BYTES))
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        raise


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--url", default=URL)
    url = parser.parse_args(argv).url
    ours = json.loads(CONTRACT.read_text(encoding="utf-8"))
    try:
        theirs = published(url)
        found = [] if theirs is None else differences(ours, theirs)
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        print(f"FAIL: the game's schema cannot be read: {type(error).__name__}.\n"
              f"Hint: open {url} and check that it is the schema file.", file=sys.stderr)
        return 1
    if theirs is None:
        print(f"The game has not published a schema yet. Nothing to compare. {url}")
        return 0
    if found:
        print("FAIL: the game and contracts/game_schema.json differ.\n  " + "\n  ".join(found)
              + "\nHint: copy the game's file over contracts/game_schema.json. Then describe each "
                "new state, map, character or boss in fixtures/reference.", file=sys.stderr)
        return 1
    print("ok    the contract and the game name the same values")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
