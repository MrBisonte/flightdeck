"""The comparison between the game's published lists and the contract's copy."""
import contextlib
import copy
import json
import pathlib
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import check_game_schema

OURS = json.loads((ROOT / "contracts" / "game_schema.json").read_text(encoding="utf-8"))


@contextlib.contextmanager
def serving(status: int, body: bytes):
    """One file on a free port of this machine."""
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args) -> None:
            pass

        def do_GET(self) -> None:
            self.send_response(status)
            self.end_headers()
            self.wfile.write(body)

    server = HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02},
                     daemon=True).start()
    try:
        yield f"http://127.0.0.1:{server.server_port}/schema.json"
    finally:
        server.shutdown()
        server.server_close()


def check(capsys, status: int, body: bytes) -> tuple[int, str]:
    with serving(status, body) as url:
        code = check_game_schema.main(["--url", url])
    printed = capsys.readouterr()
    return code, printed.out + printed.err


def test_the_same_values_in_another_order_agree(capsys):
    theirs = copy.deepcopy(OURS)
    theirs["enums"]["boss"].reverse()
    assert check(capsys, 200, json.dumps(theirs).encode())[0] == 0


def test_a_file_that_is_not_published_yet_is_no_failure(capsys):
    code, text = check(capsys, 404, b"404: Not Found")
    assert (code, "has not published a schema yet" in text) == (0, True)


def test_every_difference_is_named(capsys):
    theirs = copy.deepcopy(OURS)
    theirs["schemaVersion"] = 2
    theirs["enums"]["boss"] = [b for b in theirs["enums"]["boss"] if b != "minotaur"] + ["hydra"]
    theirs["enums"]["weather"] = ["rain"]
    code, text = check(capsys, 200, json.dumps(theirs).encode())
    assert code == 1
    for line in ("schemaVersion: the contract has 1, the game has 2",
                 "boss: only the game has 'hydra'", "boss: only the contract has 'minotaur'",
                 "weather: only the game has 'rain'"):
        assert line in text


@pytest.mark.parametrize("status, body", [(500, b""), (200, b"<html>"), (200, b"[]"),
                                          (200, b'{"schemaVersion": 1, "enums": []}')])
def test_a_file_that_cannot_be_read_fails_and_says_so(capsys, status, body):
    code, text = check(capsys, status, body)
    assert (code, "cannot be read" in text) == (1, True)
