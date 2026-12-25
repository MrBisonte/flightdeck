"""The three routes of the game server that a copy job uses.

    GET  /__flight/recordings                 the list
    GET  /__flight/recordings/<name>          one file
    POST /__flight/recordings/<name>/copied   {"sha256": "<hex>"}

A name holds the page load id, and the log of a scheduled run is public. So no
error here carries a path or a name, and none quotes the exception below it.
"""
from __future__ import annotations

import dataclasses
import enum
import hashlib
import http.client
import json
import pathlib
import re
import urllib.error
import urllib.parse
import urllib.request
from typing import Iterator

from recording_rows import RecordingError, Refusal, Refused

ROUTE = "/__flight/recordings"
TIMEOUT_S = 60
CHUNK = 1 << 20
MAX_LIST_BYTES = 20_000_000

#: The names the server serves. A name outside this could change the path.
SERVED_NAME = re.compile(r"session-[0-9A-Za-z_-]+\.jsonl")
LOCAL_HOSTS = {"localhost", "127.0.0.1"}


class ServerError(RecordingError):
    """The server refused the job, or did not answer."""


class NoAnswer(ServerError):
    """The connection failed, so nothing is known about the recording."""


class Confirmation(enum.Enum):
    CONFIRMED = 204
    CHANGED = 409
    GONE = 404


@dataclasses.dataclass(frozen=True)
class Listed:
    """One row of the list. repr leaves the name out, because it holds the cid."""

    name: str = dataclasses.field(repr=False)
    bytes: int
    last_write: int               # milliseconds since 1970, on the server's clock
    closed: bool
    copied: bool


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """urllib sends the Authorization header on to wherever a redirect points."""

    def redirect_request(self, *args, **kwargs):
        return None


def _listed(row) -> Listed | None:
    """A row the server's contract allows, or None."""
    if not isinstance(row, dict):
        return None
    name, size, last_write = row.get("name"), row.get("bytes"), row.get("lastWrite")
    if not (isinstance(name, str) and SERVED_NAME.fullmatch(name) and isinstance(size, int)
            and isinstance(last_write, int)):
        return None
    return Listed(name, size, last_write, row.get("closed") is True, row.get("copied") is True)


class RecordingServer:
    def __init__(self, url: str, key: str) -> None:
        parts = urllib.parse.urlsplit(url)
        if parts.scheme != "https" and parts.hostname not in LOCAL_HOSTS:
            raise ServerError("The server address is not https.",
                              "Set FLIGHT_SERVER_URL to an https address. The key travels with "
                              "every request.")
        if not re.fullmatch(r"[!-~]+", key):
            raise ServerError("FLIGHT_READ_KEY is not set, or holds a space or a line break.",
                              "Set it to the value the game server has.")
        self._base, self._key = url.rstrip("/") + ROUTE, key
        self._opener = urllib.request.build_opener(_NoRedirect)

    def recordings(self) -> list[Listed]:
        """What is on the server. A row that breaks the contract is left out."""
        with self._open("") as answer:
            try:
                body = json.loads(self._bytes(answer, MAX_LIST_BYTES))
                rows = body["recordings"]
                return [listed for row in rows if (listed := _listed(row))]
            except (ValueError, KeyError, TypeError, RecursionError):
                raise ServerError("The server did not answer with a list of recordings.",
                                  "Check FLIGHT_SERVER_URL.") from None

    def download(self, recording: Listed, target: pathlib.Path, max_bytes: int) -> str:
        """Write the file to target. Returns the sha256 of the bytes that arrived."""
        digest, size = hashlib.sha256(), 0
        with target.open("wb") as out:
            for chunk in self._chunks(recording):
                size += len(chunk)
                if size > max_bytes:
                    raise Refused(Refusal.TOO_LARGE)
                digest.update(chunk)
                out.write(chunk)
        return digest.hexdigest()

    def sha256(self, recording: Listed) -> str:
        """The sha256 of a file of any size, which is not kept. Refused when the file is
        no longer the one in the list."""
        digest, size = hashlib.sha256(), 0
        for chunk in self._chunks(recording):
            size += len(chunk)
            digest.update(chunk)
        if size != recording.bytes:
            raise Refused(Refusal.NOT_SENT)
        return digest.hexdigest()

    def _chunks(self, recording: Listed) -> Iterator[bytes]:
        """The file in parts. Refused at the end when a part is missing."""
        size = 0
        try:
            with self._open(f"/{recording.name}") as answer:
                announced = int(answer.headers.get("content-length", "-1"))
                while chunk := self._bytes(answer, CHUNK):
                    size += len(chunk)
                    yield chunk
        except urllib.error.HTTPError:
            raise Refused(Refusal.NOT_SENT) from None
        # http.client reads a cut stream as a short file and says nothing.
        if size != announced:
            raise Refused(Refusal.NOT_SENT)

    def confirm(self, recording: Listed, sha256: str) -> Confirmation:
        """Tell the server that it may delete these bytes, 30 days after their last write."""
        try:
            with self._open(f"/{recording.name}/copied",
                            json.dumps({"sha256": sha256}).encode()) as answer:
                return Confirmation(answer.status)
        except urllib.error.HTTPError as error:
            if error.code in (Confirmation.CHANGED.value, Confirmation.GONE.value):
                return Confirmation(error.code)
            raise ServerError(f"The server answered {error.code} to a confirmation.",
                              "The rows are stored. The next run confirms them.") from None

    @staticmethod
    def _bytes(answer, count: int) -> bytes:
        try:
            return answer.read(count)
        except (OSError, http.client.HTTPException):
            raise NoAnswer("The connection to the game server broke.",
                           "Run the job again.") from None

    def _open(self, path: str, body: bytes | None = None):
        request = urllib.request.Request(self._base + path, data=body, headers={
            "Authorization": f"Bearer {self._key}", "Content-Type": "application/json"})
        try:
            return self._opener.open(request, timeout=TIMEOUT_S)
        except urllib.error.HTTPError as error:
            if error.code == 401:
                raise ServerError("The game server refused FLIGHT_READ_KEY (401).",
                                  "Give the job and the server the same key.") from None
            if error.code == 503:
                raise ServerError("The game server has no FLIGHT_READ_KEY, or is down (503).",
                                  "Set the secret on the server, or wait for it to start.") from None
            if path == "":
                raise ServerError(f"The game server answered {error.code} to the list.",
                                  "Check FLIGHT_SERVER_URL and the version of the server.") from None
            raise
        except (OSError, http.client.HTTPException):
            raise NoAnswer("The game server did not answer.",
                           "Check FLIGHT_SERVER_URL and that the server runs.") from None
