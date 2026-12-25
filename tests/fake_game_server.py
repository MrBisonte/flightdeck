"""The recording routes of the game server, over a folder, for tests on this machine.

It follows src/server/flight-read-routes.ts in crow-archer: the same names, status
codes and rules for `closed` and `copied`. A test can break one answer on purpose.
"""
from __future__ import annotations

import contextlib
import hashlib
import json
import pathlib
import re
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROUTE = "/__flight/recordings"


class FakeGame:
    def __init__(self, folder: pathlib.Path, key: str) -> None:
        self.folder, self.key, self.url = folder, key, ""
        self.confirmed: dict[str, str] = {}
        self.open: set[str] = set()                 # names that still get records
        self.broken: dict[tuple[str, str], object] = {}   # (method, name) -> status or "cut"
        self.requests: list[tuple[str, str]] = []

    def sha256(self, name: str) -> str:
        return hashlib.sha256((self.folder / name).read_bytes()).hexdigest()

    def listing(self) -> dict:
        return {"recordings": [
            {"name": p.name, "bytes": p.stat().st_size,
             "lastWrite": int(p.stat().st_mtime * 1000),
             "closed": p.name not in self.open,
             "copied": self.confirmed.get(p.name) == self.sha256(p.name)}
            for p in sorted(self.folder.glob("*.jsonl"))]}

    def waiting(self) -> list[str]:
        return [r["name"] for r in self.listing()["recordings"] if not r["copied"]]


class _Handler(BaseHTTPRequestHandler):
    game: FakeGame

    def log_message(self, *args) -> None:
        pass

    def _send(self, status: int, body: bytes = b"", announced: int | None = None) -> None:
        self.send_response(status)
        self.send_header("content-length", str(len(body) if announced is None else announced))
        if status == 302:
            self.send_header("location", self.game.url + "/elsewhere")
        self.end_headers()
        self.wfile.write(body)

    def _answer(self, method: str) -> None:
        game, path = self.game, self.path
        name = re.sub(r"/copied$", "", path[len(ROUTE) + 1:])
        game.requests.append((method, path))
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        broken = game.broken.get((method, name))
        if self.headers.get("authorization") != f"Bearer {game.key}":
            self._send(401)
        elif broken == "hang up":
            self.close_connection = True
            self.connection.close()
        elif isinstance(broken, int):
            self._send(broken)
        elif isinstance(broken, bytes):
            self._send(200, broken)
        elif path == ROUTE:
            self._send(200, json.dumps(game.listing()).encode())
        elif not (game.folder / name).is_file():
            self._send(404)
        elif method == "GET":
            data = (game.folder / name).read_bytes()
            self._send(200, data[:-10] if broken == "cut" else data, len(data))
        elif json.loads(body)["sha256"] == game.sha256(name):
            game.confirmed[name] = game.sha256(name)
            self._send(204)
        else:
            self._send(409)

    def do_GET(self) -> None:
        self._answer("GET")

    def do_POST(self) -> None:
        self._answer("POST")


@contextlib.contextmanager
def running(folder: pathlib.Path, key: str):
    """Serve folder on a free port of this machine."""
    game = FakeGame(folder, key)
    server = ThreadingHTTPServer(("127.0.0.1", 0), type("Handler", (_Handler,), {"game": game}))
    server.handle_error = lambda *args: None        # a connection a test hung up
    game.url = f"http://127.0.0.1:{server.server_port}"
    threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02},
                     daemon=True).start()
    try:
        yield game
    finally:
        server.shutdown()
        server.server_close()
