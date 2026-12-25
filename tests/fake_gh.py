"""A stand-in for the `gh` command, with the releases of one repository in a folder.

It knows the calls that scripts/recording_store.py makes and refuses every other
one, so a new call cannot pass a test by accident.

FAKE_GH_DIR holds the state. FAKE_GH_FAIL_AT=N makes the N-th call that changes
something fail, before or after the change, as FAKE_GH_FAIL_WHEN says.
"""
import hashlib
import json
import os
import pathlib
import shutil
import sys


def home() -> pathlib.Path:
    return pathlib.Path(os.environ["FAKE_GH_DIR"])


def load() -> dict:
    empty = {"next_id": 1, "changes": 0, "releases": {}, "calls": []}
    path = home() / "state.json"
    return json.loads(path.read_text("utf-8")) if path.exists() else empty


def save(state: dict) -> None:
    (home() / "state.json").write_text(json.dumps(state), "utf-8")


def fail(state: dict, message: str) -> None:
    save(state)
    sys.exit(f"HTTP 502: {message}")


def change(state: dict, action) -> None:
    state["changes"] += 1
    due = str(state["changes"]) == os.environ.get("FAKE_GH_FAIL_AT")
    if due and os.environ.get("FAKE_GH_FAIL_WHEN") == "before":
        fail(state, "stopped before the change")
    action()
    if due:
        fail(state, "stopped after the change")


def find(state: dict, asset: int) -> tuple[dict, str]:
    for assets in state["releases"].values():
        for name, number in assets.items():
            if number == asset:
                return assets, name
    fail(state, "404 Not Found")


def digest(asset: int) -> str:
    return "sha256:" + hashlib.sha256((home() / str(asset)).read_bytes()).hexdigest()


def option(args: list[str], name: str) -> str:
    return args[args.index(name) + 1]


def upload(state: dict, tag: str, path: str) -> None:
    assets = state["releases"][tag]
    number, state["next_id"] = state["next_id"], state["next_id"] + 1
    shutil.copyfile(path, home() / str(number))
    assets[pathlib.Path(path).name] = number


def rename(state: dict, asset: int, name: str) -> None:
    assets, old = find(state, asset)
    if name in assets:
        fail(state, "422 already_exists")
    assets[name] = assets.pop(old)


def delete(state: dict, asset: int) -> None:
    assets, name = find(state, asset)
    del assets[name]


def answer(state: dict, args: list[str]) -> str:
    if args[:3] == ["api", "--paginate", "--slurp"]:
        return json.dumps([[{"tag_name": tag, "assets": [
            {"name": n, "id": i, "state": "uploaded", "digest": digest(i)}
            for n, i in assets.items()]}
            for tag, assets in state["releases"].items()]])
    if args[:2] == ["release", "create"]:
        change(state, lambda: state["releases"].setdefault(args[2], {}))
    elif args[:2] == ["release", "upload"] and args[-1] == "--clobber":
        tag, path = args[2:4]
        # The real command deletes the old asset first, as two requests.
        if pathlib.Path(path).name in state["releases"][tag]:
            change(state, lambda: state["releases"][tag].pop(pathlib.Path(path).name))
        change(state, lambda: upload(state, tag, path))
    elif args[:2] == ["release", "download"]:
        number = state["releases"][args[2]][option(args, "--pattern")]
        shutil.copyfile(home() / str(number), option(args, "--output"))
    elif args[:3] == ["api", "--method", "DELETE"]:
        change(state, lambda: delete(state, int(args[3].rsplit("/", 1)[1])))
    elif args[:3] == ["api", "--method", "PATCH"]:
        name = option(args, "-f").split("=", 1)[1]
        change(state, lambda: rename(state, int(args[3].rsplit("/", 1)[1]), name))
    else:
        sys.exit(f"fake gh does not know: {args}")
    return ""


def run(args: list[str]) -> str:
    """One call. The tests that make hundreds of them call this directly."""
    state = load()
    # `gh` must never see the two secrets of the fetch.
    state["calls"].append([*args, *(k for k in ("FLIGHT_READ_KEY", "RECORDING_CODE_KEY")
                                    if k in os.environ)])
    printed = answer(state, args)
    save(state)
    return printed


if __name__ == "__main__":
    print(run(sys.argv[1:]))
