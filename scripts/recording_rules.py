"""What a record in the public store may hold: which names, and which numbers.

A name is kept when one of three lists has it, and is `withheld` in every other case:

    contracts/game_schema.json   the copy of the game's schema that the pipeline reads
    contracts/flight_log.yml     the lists the game's schema does not have
    the game's schema, live      so a hero the game added today is kept, and the
                                 pipeline flags it until the contract has it too

The game's schema has no list for the tags of a log line, the kind of an event
and the keys of a keyboard. GAME_SOURCE holds those, each with the file of the game
that it comes from.

A number is kept when it is inside its range in LIMITS. No real run reaches a limit.
A number inside the range can still be false.
"""
from __future__ import annotations

import dataclasses
import json
import pathlib
import string
from typing import Mapping

import yaml

CONTRACTS = pathlib.Path(__file__).resolve().parents[1] / "contracts"

#: The lists that the game publishes in schema/flight-log.json.
GAME_LISTS = ("state", "mode", "map", "char", "boss", "alarm_class", "event")

#: The lists of contracts/flight_log.yml, by the name they have here.
CONTRACT_LISTS = {"visibility": "visibility", "trace_level": "trace_level", "span": "span"}

#: The names with no list in the game's schema, from the source of the game.
GAME_SOURCE = {
    # src/sim/log.ts, LogLevel.
    "log_level": ["debug", "info", "warn", "error"],
    # The first argument of each log call in src/, and attachToEvents in src/sim/log.ts.
    "log_source": ["EventBus", "trace", "recorder", "window", "loop", "transitionTo", "path",
                   "boot", "forceUnstick", "movementRefused", "unstickPlayer"],
    # The third argument of each log.error call in src/. An alarm class is one too.
    "log_code": ["uncaught", "unhandled-rejection", "loop-halted", "frame-threw"],
    # src/sim/events.ts: WeaponKind, PickupKind, MazeKeyKind, the kinds of
    # SKELETON_KILLED. src/sim/soldiers.ts: SoldierKind. src/legacy/game.js: rat.
    # MAP_GENERATED sends a map, so every map is a kind too.
    "event_kind": ["arrow", "net", "bolt", "crossbow", "pitchfork", "broom", "spear", "javelin",
                   "charge", "barrage", "sapperShot", "normal", "fire", "ice", "rat",
                   "spearman", "shieldman", "archer", "ricochet", "shield", "silver", "golden"],
    # KeyboardEvent.key, which src/legacy/game.js keeps for each key that is down.
    "key": [*string.ascii_letters, *string.digits, " ", "ArrowUp", "ArrowDown", "ArrowLeft",
            "ArrowRight", "Shift", "Control", "Alt", "Meta", "Escape", "Enter", "Tab",
            "Backspace", "CapsLock"],
}

#: The kinds that also take every name of another kind.
INCLUDES = {"log_code": "alarm_class", "event_kind": "map"}

#: 2000-01-01 and 2100-01-01, in milliseconds. A clock of the page can be wrong by years.
EPOCH_MS = (946_684_800_000, 4_102_444_800_000)
#: 30 days, for a clock that starts with the page.
PAGE_MS = (0, 30 * 24 * 60 * 60 * 1000)
#: Draw calls or pixels in one frame.
CALLS = (0, 1_000_000)
FRAME_MS = (0, 600_000)

#: The range of each number, both ends included, by its place in the record. A number
#: outside it is read as a value of the wrong type is: it becomes null. srv is not
#: here, because the server stamps it.
LIMITS: Mapping[str, tuple[float, float]] = {
    "wall": EPOCH_MS, "perf": PAGE_MS, "raf": (0, 1_000_000_000), "dpr": (0.1, 16),
    "notice": (0, 1000), "dropped": (0, 1_000_000),
    "pulse.t": (0, 7 * 24 * 60 * 60), "pulse.lastTs": PAGE_MS, "pulse.held": (0, 1_000_000),
    "pulse.hp": (0, 1000), "pulse.kills": (0, 100_000), "pulse.crows": (0, 10_000),
    "pulse.skels": (0, 10_000), "pulse.soldiers": (0, 10_000), "pulse.arrows": (0, 10_000),
    "events.id": (0, 10_000_000), "events.timestamp": EPOCH_MS,
    "blockers.frozen": (0, 3600), "blockers.dashing": (0, 3600),
    "blockers.x": (-100_000, 100_000), "blockers.y": (-100_000, 100_000),
    "trace.frames": (0, 10_000),
    "trace.spans.ms": FRAME_MS, "trace.spans.msMax": FRAME_MS, "trace.spans.fillRect": CALLS,
    "trace.spans.drawImage": CALLS, "trace.spans.fill": CALLS, "trace.spans.stroke": CALLS,
    "trace.spans.px": (0, 1_000_000_000),
    # The numbers in one line of a trace summary, by the names that trace_row gives them.
    "events.data.rows.ms": FRAME_MS, "events.data.rows.ms_max": FRAME_MS,
    "events.data.rows.fill": CALLS, "events.data.rows.img": CALLS,
    "events.data.rows.mpx": (0, 1000),
}

#: The fields that the server writes, so no sender sets them.
STAMPED = frozenset({"srv"})

#: More keys than two hands hold down.
MAX_HELD_KEYS = 16


def _contract() -> dict:
    """The contract, with every value as text. The other loaders read `off` as false."""
    return yaml.load((CONTRACTS / "flight_log.yml").read_text(encoding="utf-8"),
                     Loader=yaml.BaseLoader)


def most_events() -> int:
    """How many events a record keeps: one more than the largest cap of the contract,
    so the pipeline still sees that a record breaks the cap."""
    caps = _contract()["caps"]
    return 1 + max(int(entries[-1]["value"]) for name, entries in caps.items()
                   if name.startswith("events_per_"))


def _contract_names() -> dict[str, frozenset[str]]:
    contract = _contract()
    game = json.loads((CONTRACTS / "game_schema.json").read_text(encoding="utf-8"))["enums"]
    names = {kind: frozenset(game[kind]) for kind in GAME_LISTS}
    names |= {kind: frozenset(contract["enums"][name]) for kind, name in CONTRACT_LISTS.items()}
    names["record_kind"] = frozenset(contract["record_kinds"])
    names |= {kind: frozenset(values) for kind, values in GAME_SOURCE.items()}
    return names


@dataclasses.dataclass(frozen=True)
class Names:
    """The names a public file may hold, by kind.

    listed is what this repository lists, and is trusted. from_game is what the game's
    schema says today. It comes over the network, so the reader of a recording checks
    each of its values against the `wire_name` rule before it uses one.
    """

    listed: Mapping[str, frozenset[str]]
    from_game: Mapping[str, frozenset[str]]

    @classmethod
    def of(cls, game_schema: object) -> Names:
        """The names of the contract, with those of the game's schema when it has one.

        game_schema is the content of the game's schema/flight-log.json, or None when
        the game publishes none. ValueError when it is another file.
        """
        if game_schema is None:
            return cls(_contract_names(), {})
        try:
            enums = game_schema["enums"]
            from_game = {kind: frozenset(enums[kind]) for kind in GAME_LISTS}
        except (KeyError, TypeError):
            raise ValueError("the game's schema lacks a list") from None
        if not all(isinstance(name, str) for names in from_game.values() for name in names):
            raise ValueError("the game's schema names a value that is no text")
        return cls(_contract_names(), from_game)

    def allowed(self, checked_from_game: Mapping[str, frozenset[str]]) -> dict[str, frozenset[str]]:
        """Every kind with its names. checked_from_game is from_game, less each value
        that is no name."""
        names = {kind: values | checked_from_game.get(kind, frozenset())
                 for kind, values in self.listed.items()}
        for kind, other in INCLUDES.items():
            names[kind] |= names[other]
        return names
