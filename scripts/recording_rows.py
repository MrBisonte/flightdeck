"""Turn a recording from the game server into rows that are safe to publish.

Anybody can post to the game server, and the store these rows go to is public.
So nothing is copied. Each record is read under the fixed schema of
pipeline/00_raw.sql and built again, value by value, by the rule of its type:

    name              kept when the contract or the game's schema lists it, and
                      `withheld` in every other case
    other text        `withheld`
    number            kept inside the range that scripts/recording_rules.py gives it,
                      and null outside. Infinity and NaN are in no range
    true or false     kept
    list, map         the first items, and the entries with a listed key
    free form object  emptied

`href` keeps its origin when fixtures/reference/origins.csv lets it publish, and
never a path or a query.
`events.data` is a free form object with two parts the pipeline reads, so those two
stay: the `kind` of a game event, as a name, and the `rows` of a trace, each built
again from its span and its numbers.

The rebuild walks the type that read_wire returns. A field that the raw layer
gains later is therefore covered on the day it is added, by the strict rule.

The lists and the ranges are in scripts/recording_rules.py. The rules for a build id,
an origin, a page load and a trace row live in the pipeline SQL. This module loads
those macros and holds no second copy.
"""
from __future__ import annotations

import dataclasses
import enum
import hashlib
import hmac
import pathlib
import re
from typing import Mapping

import duckdb

from recording_rules import LIMITS, MAX_HELD_KEYS, STAMPED, Names, most_events
from sanitize_flightlog import (BROWSER_FAMILIES, KNOWN_FAMILIES, MASK, listed_origins,
                                public_stand_ins)

ROOT = pathlib.Path(__file__).resolve().parents[1]

#: The columns of a store file, in order.
STORE_COLUMNS = ("session_id", "page_load", "code_tag", "line_no", "wire")

#: The macros the rebuild uses, by the pipeline file that defines them.
MACROS = {
    "00_raw.sql": {"read_wire"},
    "10_typed.sql": {"wire_name", "build_name", "page_load_hash", "is_game_event",
                     "origin_of", "trace_frames", "trace_row"},
}

#: How many leading characters of a cid make the code a player quotes.
CODE_LENGTH = 8

#: A shorter key would let a reader of the public files try every code.
MIN_KEY_LENGTH = 32

CREATED_MACRO = re.compile(r"CREATE OR REPLACE MACRO (\w+)")
SESSION_ID = r"\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-\d{3}Z"
CID = r"[0-9A-Za-z-]{8,64}"
RECORDING_NAME = re.compile(rf"session-({SESSION_ID})_({CID})\.jsonl")
OLD_NAME = re.compile(rf"session-({SESSION_ID})\.jsonl")


class RecordingError(Exception):
    """A failure with a sentence for the log and a hint that says what to do.

    The log of a scheduled run is public, so neither may hold a page load id, a
    key, or text from a recording.
    """

    def __init__(self, message: str, hint: str) -> None:
        super().__init__(message)
        self.hint = hint


class Refusal(enum.Enum):
    """Why a recording is not in the store. It stays on the server, unconfirmed."""

    NO_PAGE_LOAD = "the file name holds no page load id, so no code could delete it later"
    NO_NOTICE = "no hello record says that the player saw the publication notice"
    NO_RECORDS = "no line is a record of this page load"
    TOO_LARGE = "it is over the size limit"
    UNREADABLE = "DuckDB cannot read it"
    NOT_SENT = "the server answered with an error, or sent another length than it announced"


class Refused(Exception):
    """One recording cannot enter the store. The others go on."""

    def __init__(self, reason: Refusal) -> None:
        super().__init__(reason.value)
        self.reason = reason


class CodeKey:
    """The secret that turns a recording code into a tag a public file may hold."""

    def __init__(self, secret: str) -> None:
        if len(secret) < MIN_KEY_LENGTH:
            raise RecordingError(
                f"RECORDING_CODE_KEY is missing or shorter than {MIN_KEY_LENGTH} characters.",
                "Set it to the output of: openssl rand -hex 32")
        self._secret = secret.encode()

    def tag(self, code: str) -> str:
        """The tag of a code. A plain hash of 8 characters could be reversed."""
        return hmac.new(self._secret, code.encode(), hashlib.sha256).hexdigest()[:32]


@dataclasses.dataclass(frozen=True)
class PageLoad:
    """One page load of one file. repr leaves the cid out, so no log can show it."""

    session_id: str
    cid: str = dataclasses.field(repr=False)

    @classmethod
    def from_name(cls, name: str) -> PageLoad | None:
        """Read `session-<ISO>_<cid>.jsonl`. None for every other name."""
        match = RECORDING_NAME.fullmatch(name)
        return cls(match[1], match[2]) if match else None

    @property
    def month(self) -> str:
        return self.session_id[:7]

    @property
    def code(self) -> str:
        return self.cid[:CODE_LENGTH]


def session_of(name: str) -> str | None:
    """The time in a file name of either kind, which is safe to print."""
    match = RECORDING_NAME.fullmatch(name) or OLD_NAME.fullmatch(name)
    return match[1] if match else None


def load_macros(con: duckdb.DuckDBPyConnection) -> None:
    """Create the pipeline's own macros in con, from the pipeline's own files."""
    for file, wanted in MACROS.items():
        text = (ROOT / "pipeline" / file).read_text(encoding="utf-8")
        found = set()
        for statement in duckdb.extract_statements(text):
            created = CREATED_MACRO.search(statement.query)
            if created and created[1] in wanted:
                con.execute(statement)
                found.add(created[1])
        if found != wanted:
            raise RecordingError(f"pipeline/{file} no longer defines {sorted(wanted - found)}.",
                                 "Update MACROS in scripts/recording_rows.py.")


# --------------------------------------------------------------------------
# The SQL that builds a record again
# --------------------------------------------------------------------------
def _withheld(value: str) -> str:
    return f"CASE WHEN {value} IS NOT NULL THEN 'withheld' END"


def _family(value: str) -> str:
    """The browser family, by the sanitizer's own table."""
    known = ", ".join(f"'{family}'" for family in sorted(KNOWN_FAMILIES))
    tokens = " ".join(f"WHEN contains({value}, '{token}') THEN '{family}'"
                      for token, family in BROWSER_FAMILIES)
    return (f"CASE WHEN {value} IS NULL THEN NULL WHEN {value} IN ({known}) THEN {value} "
            f"{tokens} ELSE 'Other' END")


def _origin(value: str) -> str:
    """The origin alone, in the form the reference allows in public. An origin that no
    row names gets the reference's mask, as in the sanitizer."""
    public = public_stand_ins()
    known = " ".join(f"WHEN '{origin}' THEN '{public[origin] + '/' if origin in public else 'withheld'}'"
                     for origin in sorted(listed_origins()))
    return (f"CASE WHEN {value} IS NULL THEN NULL ELSE CASE origin_of({value}) "
            f"WHEN '' THEN 'withheld' {known} ELSE '{MASK}/' END END")


#: The fields with a rule of their own. A message and a stack are free text even
#: when they are one word.
FIELD_RULES = {
    "cid": lambda value: f"page_load_hash({value})",
    "build": lambda value: f"build_name({value})",
    "ua": _family,
    "href": _origin,
    "msg": _withheld,
    "stack": _withheld,
}

#: The text fields that hold a name, with the kind of name. A text field that is
#: not here and not in FIELD_RULES is withheld.
NAME_KINDS = {
    "kind": "record_kind", "vis": "visibility", "class": "alarm_class",
    "pulse.state": "state", "pulse.mode": "mode", "pulse.map": "map", "pulse.char": "char",
    "pulse.boss": "boss",
    "blockers.state": "state", "blockers.char": "char", "blockers.map": "map",
    "blockers.snipeKeyName": "key", "blockers.heldKeys": "key",
    "trace.level": "trace_level",
    "events.level": "log_level", "events.source": "log_source", "events.code": "log_code",
}

#: The maps, with the kind of name that a key is. An entry with another key is dropped.
MAP_KEYS = {"trace.spans": "span"}

#: The numbers of a trace row, in the order of the text, with the type that each has.
TRACE_NUMBERS = (("ms", "DOUBLE"), ("ms_max", "DOUBLE"), ("fill", "BIGINT"), ("img", "BIGINT"),
                 ("mpx", "DOUBLE"))


def _field(owner: str, name: str) -> str:
    return f"struct_extract({owner}, '{name}')"


def _is_trace(event: str) -> str:
    return f"coalesce({_field(event, 'source')} = 'trace', false)"


def _in_range(value: str, path: str) -> str:
    """The condition that a number is inside its range."""
    if path not in LIMITS:
        raise RecordingError(f"No range says which {path} is a real number of the game.",
                             "Add one to LIMITS in scripts/recording_rules.py.")
    low, high = LIMITS[path]
    return f"{value} BETWEEN {low} AND {high}"


class Rebuild:
    """Writes the SQL that builds a record again with only what may be public in it.

    names has every kind of name with the values that are allowed.
    """

    def __init__(self, names: Mapping[str, frozenset[str]]) -> None:
        self._names = names
        #: The fields whose rule depends on another field of the same object.
        self._event_rules = {"events.message": self._message, "events.data": self._event_data}
        #: The lists, each with the rule that builds it again and how many items it keeps.
        self._list_rules = {"events": (self._in_order, most_events()),
                            "blockers.heldKeys": (self._one_of_each, MAX_HELD_KEYS)}

    def _listed(self, value: str, kind: str) -> str:
        """The condition that a list has this name."""
        listed = ", ".join("'" + name.replace("'", "''") + "'" for name in sorted(self._names[kind]))
        return f"{value} IN ({listed or 'NULL'})"

    def _name(self, value: str, kind: str) -> str:
        """The name when a list has it, and `withheld` in every other case."""
        return (f"CASE WHEN {self._listed(value, kind)} THEN {value} "
                f"WHEN {value} IS NOT NULL THEN 'withheld' END")

    def _message(self, event: str) -> str:
        """A game event is a name from a list, and a trace says how many frames it
        covers. Every other source writes a sentence, `window` the text of an exception."""
        source, sent = _field(event, "source"), _field(event, "message")
        return (f"CASE WHEN {sent} IS NULL THEN NULL "
                f"WHEN is_game_event({source}) THEN {self._name(sent, 'event')} "
                f"WHEN {_is_trace(event)} THEN coalesce(trace_frames({sent}) || ' frames', 'withheld') "
                "ELSE 'withheld' END")

    def _trace_rows(self, sent: str) -> str:
        """The rows of a trace that parse, written again from what they hold. One row
        for each span at most. A row of another span does not survive, and neither does
        a number outside its range or too long for the pattern of trace_row."""
        parsed = f"list_transform(TRY_CAST({sent} AS VARCHAR[]), lambda r: trace_row(r))"
        numbers = []
        for name, dtype in TRACE_NUMBERS:
            number = f"TRY_CAST(p.{name} AS {dtype})"
            numbers.append(f"CASE WHEN {_in_range(number, f'events.data.rows.{name}')} "
                           f"THEN {number} END")
        span = f"CASE WHEN {self._listed('p.span', 'span')} THEN p.span END"
        # || gives NULL when one of its parts is NULL.
        text = ("{} || ' ' || {} || 'ms max ' || {} || ' ' || {} || ' fill ' "
                "|| {} || ' img ' || {} || 'Mpx'").format(span, *numbers)
        rows = (f"list_filter(list_transform({parsed}, lambda p: {text}), "
                "lambda w: trace_row(w).span <> '')")
        return f"list_slice({rows}, 1, {len(self._names['span'])})"

    def _event_data(self, event: str) -> str:
        """The parts of a free form object that the pipeline reads, and no other key:
        the kind of a game event, and the rows of a trace."""
        data, source = _field(event, "data"), _field(event, "source")
        sent_kind = self._name(f"{data}['kind'] ->> '$'", "event_kind")
        kind = f"CASE WHEN is_game_event({source}) THEN {sent_kind} END"
        sent = f"{data}['rows']"
        rows = f"CASE WHEN {_is_trace(event)} THEN {self._trace_rows(sent)} END"
        return (f"CASE WHEN {data} IS NOT NULL THEN map_from_entries(list_filter(["
                f"struct_pack(k := 'kind', v := CASE WHEN {kind} IS NOT NULL THEN to_json({kind}) END), "
                f"struct_pack(k := 'rows', v := CASE WHEN {rows} IS NOT NULL THEN to_json({rows}) END)], "
                "lambda part: part.v IS NOT NULL)) END")

    def _struct(self, value: str, dtype, path: str, depth: int) -> str:
        parts = []
        for name, child in dtype.children:
            child_path = f"{path}.{name}" if path else name
            clean = (self._event_rules[child_path](value) if child_path in self._event_rules
                     else self.sql(_field(value, name), child, child_path, depth))
            parts.append(f'"{name}" := {clean}')
        return f"CASE WHEN {value} IS NOT NULL THEN struct_pack({', '.join(parts)}) END"

    def _map(self, value: str, dtype, path: str, depth: int) -> str:
        """Keep the entries whose key is a name of the list for this map."""
        item, (_, value_type) = f"e{depth}", dtype.children
        if path not in MAP_KEYS or str(value_type[1]) == "JSON":
            raise RecordingError(f"No rule says what of {path} may be public.",
                                 "Add one to MAP_KEYS in scripts/recording_rows.py.")
        clean = self.sql(f"{item}.value", value_type[1], path, depth + 1)
        return (f"map_from_entries(list_transform(list_filter(map_entries({value}), "
                f"lambda {item}: {self._listed(f'{item}.key', MAP_KEYS[path])}), "
                f"lambda {item}: struct_pack(k := {item}.key, v := {clean})))")

    @staticmethod
    def _in_order(value: str, item: str, clean: str) -> str:
        return f"list_transform({value}, lambda {item}: {clean})"

    def _one_of_each(self, value: str, item: str, clean: str) -> str:
        """Each value that was sent once, in the order of the alphabet. So the order in
        which a sender wrote the values carries nothing. Two values that no list has are
        two times `withheld`, because the pipeline counts the values."""
        return f"list_sort({self._in_order(f'list_distinct({value})', item, clean)})"

    def _list(self, value: str, dtype, path: str, depth: int) -> str:
        """The first items of a list, each built again."""
        if path not in self._list_rules:
            raise RecordingError(f"No rule says how long {path} may be.",
                                 "Add one to Rebuild in scripts/recording_rows.py.")
        rebuild, most = self._list_rules[path]
        item = f"e{depth}"
        clean = self.sql(item, dtype.children[0][1], path, depth + 1)
        return f"list_slice({rebuild(value, item, clean)}, 1, {most})"

    def _number(self, value: str, kind: str, path: str) -> str:
        """The number when it is inside its range. Infinity and NaN are in no range."""
        if path in STAMPED:
            return f"CAST({value} AS BIGINT)"
        # A clock is a DECIMAL, which JSON would print as 1.0.
        kept = f"CAST({value} AS BIGINT)" if kind == "decimal" else value
        return f"CASE WHEN {_in_range(value, path)} THEN {kept} END"

    def sql(self, value: str, dtype, path: str = "", depth: int = 0) -> str:
        """The SQL that builds value again."""
        if path in FIELD_RULES:
            return FIELD_RULES[path](value)
        kind = dtype.id
        if kind == "struct":
            return self._struct(value, dtype, path, depth)
        if kind == "list":
            return self._list(value, dtype, path, depth)
        if kind == "map":
            return self._map(value, dtype, path, depth)
        if kind == "varchar":
            return self._name(value, NAME_KINDS[path]) if path in NAME_KINDS else _withheld(value)
        if kind in ("double", "decimal", "integer"):
            return self._number(value, kind, path)
        if kind == "boolean":
            return value
        raise RecordingError(f"The raw layer reads a {kind}, and no rule here makes one safe.",
                             "Add the type to Rebuild in scripts/recording_rows.py.")


#: The keys of `events.data` that Rebuild keeps. Every other key is reported by name.
EVENT_DATA_KEYS = ["kind", "rows"]


def _objects(dtype, json_path: str = "$", label: str = ""):
    """Every object with named fields: where it is, what to call it, its fields."""
    if dtype.id == "list":
        yield from _objects(dtype.children[0][1], f"{json_path}[*]", label)
    elif str(dtype) == "MAP(VARCHAR, JSON)":
        yield json_path, label, EVENT_DATA_KEYS
    elif dtype.id == "map":
        yield from _objects(dtype.children[1][1], f"{json_path}.*", label)
    elif dtype.id == "struct":
        yield json_path, label, [name for name, _ in dtype.children]
        for name, child in dtype.children:
            yield from _objects(child, f"{json_path}.{name}", f"{label}{name}.")


# --------------------------------------------------------------------------
# The rows
# --------------------------------------------------------------------------
class SafeRows:
    """Collects the rows of many recordings in the temporary table `fresh`."""

    def __init__(self, con: duckdb.DuckDBPyConnection, key: CodeKey, names: Names) -> None:
        self._con, self._key = con, key
        #: Fields the raw layer does not name, as `pulse.locale`. A sender chooses the
        #: names, so no public log may print one.
        self.unread_fields: set[str] = set()
        # One thread, so the line numbers follow the file.
        con.execute("SET threads = 1")
        load_macros(con)
        wire = con.sql("SELECT read_wire('{}'::JSON) AS wire").types[0]
        self._rebuilt = Rebuild(names.allowed(self._checked(names.from_game))).sql("wire", wire)
        self._objects = list(_objects(wire))
        con.execute("CREATE OR REPLACE TEMP TABLE fresh (session_id VARCHAR, page_load VARCHAR, "
                    "code_tag VARCHAR, line_no INTEGER, wire VARCHAR)")

    def _checked(self, from_game: Mapping[str, frozenset[str]]) -> dict[str, frozenset[str]]:
        """The names of the game's schema that are names by the rule of the pipeline."""
        return {kind: frozenset(name for name, in self._con.execute(
                    "SELECT name FROM (SELECT unnest(?::VARCHAR[]) AS name) "
                    "WHERE wire_name(name) = name", [sorted(values)]).fetchall())
                for kind, values in from_game.items()}

    def read(self, path: pathlib.Path) -> None:
        """Read one file. The next calls of add take their records from it."""
        try:
            self._con.execute(
                "CREATE OR REPLACE TEMP TABLE lines AS "
                "SELECT CAST(row_number() OVER () AS INTEGER) AS line_no, json AS line, "
                "read_wire(json) AS wire "
                "FROM read_ndjson_objects(?, ignore_errors = true, maximum_object_size = 20000000)",
                [path.as_posix()])
        except duckdb.Error as exc:
            raise Refused(Refusal.UNREADABLE) from exc

    def require_notice(self, page: PageLoad) -> None:
        """Refuse a page load whose player saw no publication notice."""
        records, shown = self._con.execute(
            "SELECT count(*), count(*) FILTER (wire.kind = 'hello' AND wire.notice >= 1) "
            "FROM lines WHERE wire.cid = ?", [page.cid]).fetchone()
        if not records:
            raise Refused(Refusal.NO_RECORDS)
        if not shown:
            raise Refused(Refusal.NO_NOTICE)

    def add(self, page: PageLoad) -> int:
        """Add the records of one page load. Returns how many there are.

        A line that is no record, or a record of another page load, is left out.
        """
        try:
            self._con.execute(
                f"CREATE OR REPLACE TEMP TABLE safe AS SELECT line_no, "
                f"CAST(to_json({self._rebuilt}) AS VARCHAR) AS wire FROM lines WHERE wire.cid = ?",
                [page.cid])
            self._note_unread_fields(page)
        except duckdb.Error as exc:
            raise Refused(Refusal.UNREADABLE) from exc
        count = self._con.execute("SELECT count(*) FROM safe").fetchone()[0]
        if not count:
            raise Refused(Refusal.NO_RECORDS)
        self._con.execute(
            "INSERT INTO fresh SELECT ?, page_load_hash(?), ?, line_no, wire FROM safe",
            [page.session_id, page.cid, self._key.tag(page.code)])
        return count

    def lines_left_out(self, page: PageLoad) -> int:
        """How many lines of the file are no record of this page load."""
        return self._con.execute("SELECT count(*) FROM lines WHERE wire.cid IS DISTINCT FROM ?",
                                 [page.cid]).fetchone()[0]

    def _note_unread_fields(self, page: PageLoad) -> None:
        for json_path, label, known in self._objects:
            found = "json_extract(line, ?)" if "*" in json_path else "[json_extract(line, ?)]"
            rows = self._con.execute(
                f"WITH found AS (SELECT unnest({found}) AS o FROM lines WHERE wire.cid = ?), "
                "names AS (SELECT DISTINCT unnest(json_keys(o)) AS name FROM found) "
                "SELECT name FROM names WHERE wire_name(name) = name "
                "AND NOT list_contains(?, name) ORDER BY name LIMIT 20",
                [json_path, page.cid, known]).fetchall()
            self.unread_fields.update(f"{label}{name}" for name, in rows)
