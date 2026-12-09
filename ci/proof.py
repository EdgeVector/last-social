#!/usr/bin/env python3
"""Prove the Last Social skeleton.

On macOS this creates a Family database with People, writes one record of each
social schema through the app, reads each back, then checks the local feed.
On Linux it checks the manifest and the workflow. Released LastDB is Apple
silicon only, so this file never tries to run a node there.

Nothing here sleeps, polls, or retries. A command runs once.
"""

from __future__ import annotations

from datetime import datetime
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
PEOPLE_REVISION = "035cafd5f85fd2a209dc4be68b545af1a40cf968"
PEOPLE_URL = "https://github.com/EdgeVector/people.git"
SCHEMAS = (
    "social/Album",
    "social/AlbumItem",
    "social/Photo",
    "social/Comment",
    "social/Post",
    "social/Reaction",
    "social/Member",
)
WHEN = "2026-12-08T00:00:00Z"
PHOTO = "ab" * 32
ALBUM = "album-family"
POST_ID = "01900000-0000-7000-8000-000000000001"
HEX64 = re.compile(r"[0-9a-f]{64}\Z")
REDACT_LINE = re.compile(r"phrase|mnemonic|private key|BEGIN |token|password", re.I)


class ProofError(Exception):
    pass


def show(text, secret=""):
    if not text:
        return
    if secret:
        text = text.replace(secret, "<node-key>")
    for line in text.splitlines()[-40:]:
        print("[redacted]" if REDACT_LINE.search(line) else line, flush=True)


def run(argv, *, timeout, env=None, secret="", echo=True):
    shown = " ".join(shlex.quote(part) for part in argv)
    if secret:
        shown = shown.replace(secret, "<node-key>")
    print("+ " + shown, flush=True)
    try:
        result = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, env=env, cwd=ROOT)
    except subprocess.TimeoutExpired as error:
        raise ProofError(f"command exceeded {timeout}s: {argv[0]}") from error
    if result.returncode != 0:
        show(result.stdout, secret)
        show(result.stderr, secret)
        raise ProofError(f"command failed ({result.returncode}): {argv[0]}")
    if echo:
        show(result.stdout, secret)
    return result


def require(condition, message):
    if not condition:
        raise ProofError(message)


def git_env():
    env = os.environ.copy()
    for name in ("GH_TOKEN", "GITHUB_TOKEN", "GIT_ASKPASS"):
        env.pop(name, None)
    env["GIT_TERMINAL_PROMPT"] = "0"
    return env


def clone_people():
    destination = Path(os.environ.get("RUNNER_TEMP", tempfile.gettempdir())) / "people-last-social"
    if destination.exists():
        raise ProofError(f"{destination} already exists")
    env = git_env()
    run(["git", "clone", "--no-checkout", "--filter=blob:none", PEOPLE_URL, str(destination)],
        timeout=180, env=env)
    run(["git", "-C", str(destination), "checkout", "--detach", PEOPLE_REVISION], timeout=60, env=env)
    head = subprocess.run(
        ["git", "-C", str(destination), "rev-parse", "HEAD"],
        check=True, capture_output=True, text=True, env=env).stdout.strip()
    require(head == PEOPLE_REVISION, "People checkout is not the pinned revision")
    require((destination / "lastdb-app.json").is_file(), "People checkout has no manifest")
    print(f"People source: {PEOPLE_REVISION}", flush=True)
    return destination


def dev(*args, timeout=120, secret="", echo=True):
    return run(["lastdb", "dev", *args], timeout=timeout, secret=secret, echo=echo)


def install_checkout(directory):
    """Install a local checkout. --accept-install is the owner's consent."""
    dev(
        "exec", "owner", "--",
        "lastdb", "app", "install", "--from-checkout", str(directory), "--accept-install",
        timeout=180,
    )


def app_json(*args, secret=""):
    result = dev(
        "exec", "owner", "--",
        "lastdb", "--db", "family", "app", "run", "last-social",
        "last-social", "--json", *args,
        timeout=60, secret=secret)
    try:
        return json.loads(result.stdout)
    except ValueError as error:
        raise ProofError("the app did not print JSON") from error


def owner_home():
    """The session owner's identity home. share contact will not infer it."""
    result = dev("status", "--json", timeout=30, echo=False)
    try:
        body = json.loads(result.stdout)
    except ValueError as error:
        raise ProofError("lastdb dev status did not print JSON") from error
    nodes = body.get("nodes") if isinstance(body, dict) else None
    home = None
    if isinstance(nodes, list):
        for row in nodes:
            if isinstance(row, dict) and row.get("name") == "owner":
                home = row.get("home")
                break
    path = Path(home) if isinstance(home, str) else None
    require(path is not None and path.is_absolute(), "the owner identity home is not an absolute path")
    return str(path)


def node_key():
    directory = Path(tempfile.mkdtemp(prefix="last-social-contact-", dir="/tmp"))
    path = directory / "contact"
    try:
        result = dev(
            "exec", "owner", "--",
            "lastdb", "--data-dir", owner_home(), "share", "contact", "--out", str(path),
            timeout=30, echo=False)
    finally:
        shutil.rmtree(directory, ignore_errors=True)
    try:
        body = json.loads(result.stdout)
    except ValueError as error:
        raise ProofError("lastdb share contact did not print JSON") from error
    key = body.get("recipient_public_key") if isinstance(body, dict) else None
    require(isinstance(key, str) and HEX64.fullmatch(key), "the node key is not 64 hex characters")
    print("node key: 64 hex public key", flush=True)
    return key


def records(database, node):
    album_target = {"database": database, "schema": "social/Album", "key": ALBUM}
    post_target = {"database": database, "schema": "social/Post", "key": POST_ID}
    return (
        ("social/Album", ALBUM, None, {
            "title": "Family", "description": "The family album.",
            "cover_photo_id": PHOTO, "created_at": WHEN,
        }),
        ("social/AlbumItem", ALBUM, PHOTO, {
            "photo_id": PHOTO, "added_by": node, "position": 1,
        }),
        ("social/Photo", PHOTO, None, {
            "photo_taken_at": WHEN, "photo_caption": "Porch",
            "image_width_pixels": 640, "image_height_pixels": 480,
            "file_media_type": "image/jpeg", "file_size_bytes": 1024,
            "camera_make": "Last", "camera_model": "Social",
            "geographic_latitude_degrees": 37.5, "geographic_longitude_degrees": -122.5,
        }),
        ("social/Comment", ALBUM, "comment-1", {
            "target": album_target, "author_id": node,
            "social_comment_text": "Hello", "created_at": WHEN,
        }),
        ("social/Post", POST_ID, None, {
            "title": "Hello", "body": "A family post.", "kind": "text",
            "album_id": ALBUM, "created_at": WHEN, "updated_at": WHEN,
        }),
        ("social/Reaction", "social/Post:" + POST_ID, node, {
            "target": post_target, "kind": "like", "created_at": WHEN,
        }),
        ("social/Member", node, None, {
            "node_key": node, "display_name": "Owner",
            "joined_at": WHEN, "avatar_photo_id": PHOTO,
        }),
    )


def write_and_read(samples, secret):
    for schema, key, range_key, record in samples:
        payload = json.dumps(record, separators=(",", ":"))
        args = ["record", "create", schema, "--db", "family", "--key", key]
        if range_key is not None:
            args.extend(["--range", range_key])
        args.extend(["--record", payload])
        created = app_json(*args, secret=secret)
        require(created.get("schema") == schema and created.get("key") == key, f"{schema} create did not echo its key")
        if range_key is not None:
            require(created.get("range") == range_key, f"{schema} create did not echo its range")
        show_args = ["show", schema, key, "--db", "family"]
        if range_key is not None:
            show_args.extend(["--range", range_key])
        shown = app_json(*show_args, secret=secret)
        require(shown.get("record") == record, f"{schema} read differs from the record written")
        print(f"round-trip {schema}", flush=True)


def spec_time(value):
    text = value[:-1] + "+00:00" if value.endswith("Z") else value
    moment = datetime.fromisoformat(text)
    if moment.tzinfo is None:
        raise ProofError(f"a feed time has no timezone ({value})")
    return moment


def spec_key(post):
    """Newest min(created_at, first_seen_at), then post_id descending."""
    return (min(spec_time(post["created_at"]), spec_time(post["first_seen_at"])), post["post_id"])


def prove_feed(secret):
    later = app_json(
        "post", "create", "--db", "family", "--title", "Later",
        "--body", "The later note.", "--kind", "text", secret=secret)
    newest = app_json(
        "post", "create", "--db", "family", "--title", "Newest",
        "--body", "The newest note.", "--kind", "text", secret=secret)
    feed = app_json("feed", "--db", "family", secret=secret)
    posts = feed.get("posts")
    require(isinstance(posts, list), "the feed has no posts")
    ids = [post.get("post_id") for post in posts]
    require(len(posts) == 3 and len(posts) <= 30, f"the feed has {len(posts)} posts, expected 3")
    require(set(ids[:2]) == {later["post_id"], newest["post_id"]}, "the two new posts are not the newest")
    require(ids[2] == POST_ID, "the older family post is not last")
    require(ids == [post["post_id"] for post in sorted(posts, key=spec_key, reverse=True)],
            "the feed is not ordered by min(created_at, first_seen_at), then post_id")
    print("feed newest first: " + " ".join(ids), flush=True)


def link_launcher():
    """The managed installer starts restricted apps from ~/.local/bin/lastdb."""
    target = shutil.which("lastdb")
    require(bool(target), "lastdb is not on PATH")
    destination = Path.home() / ".local" / "bin" / "lastdb"
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.is_symlink() or destination.exists():
        destination.unlink()
    destination.symlink_to(target)
    print(f"+ ln -s {target} {destination}", flush=True)


def prove_node():
    os.environ.setdefault("XDG_STATE_HOME", "/tmp/lastdb-state")
    os.environ.setdefault("PYTHONPYCACHEPREFIX", "/tmp/pycache")
    # Session directories must be private. A looser umask makes dev up refuse them.
    os.umask(0o077)
    link_launcher()
    people = clone_people()
    try:
        dev("up", timeout=180)
        # A managed checkout install, with owner consent. dev-install registers a
        # grant and does not leave the receipt `lastdb app run` starts from.
        # People is installed first so the people ^1.2.0 dependency is present.
        install_checkout(people)
        created = dev(
            "exec", "owner", "--",
            "python3", "-B", str(people / "src" / "people"),
            "--json", "db", "create", "family", "--setup", "last-social-v1",
            timeout=180)
        body = json.loads(created.stdout)
        database = body.get("databaseId")
        require(body.get("name") == "family" and body.get("setupName") == "last-social-v1",
                "People did not create the family database from last-social-v1")
        require(isinstance(database, str) and HEX64.fullmatch(database), "the family database id is not 64 hex")
        require(set(body.get("definitions") or {}) == set(SCHEMAS), "the family database is missing a social schema")
        print(f"family database created with {len(SCHEMAS)} schemas", flush=True)
        install_checkout(ROOT)
        secret = node_key()
        write_and_read(records(database, secret), secret)
        prove_feed(secret)
        print("last-social proof: seven records round-tripped and the feed is newest first", flush=True)
    finally:
        subprocess.run(["lastdb", "dev", "down", "--delete"], cwd=ROOT, check=False)


def compile_sources():
    os.environ.setdefault("PYTHONPYCACHEPREFIX", "/tmp/pycache")
    modules = sorted(str(path) for path in [*ROOT.joinpath("src").glob("*.py"), *ROOT.joinpath("ci").glob("*.py")])
    modules.append(str(ROOT / "src" / "last-social"))
    run([sys.executable, "-B", "-m", "py_compile", *modules], timeout=30)
    manifest_text = (ROOT / "lastdb-app.json").read_text(encoding="utf-8")
    manifest = json.loads(manifest_text)
    require(manifest["app_id"] == "last-social", "app_id is not last-social")
    require(manifest["dependencies"] == {"people": "^1.2.0"}, "dependencies are not people ^1.2.0")
    require(manifest["access"]["read"] == list(SCHEMAS), "access.read is not the seven social schemas")
    require(manifest["access"]["write"] == list(SCHEMAS), "access.write is not the seven social schemas")
    require(manifest["access"]["extensions"] == ["databases", "changes"], "extensions are not databases and changes")
    require("mailbox" not in manifest_text, "the manifest names the mailbox")
    declared = [item.get("name") for item in manifest.get("schemas") or []]
    require(declared == list(SCHEMAS), "schemas must list the seven social definitions and nothing else")
    workflow = (ROOT / ".github" / "workflows" / "proof.yml").read_text(encoding="utf-8")
    require(re.search(r"(?m)^  pull_request:\s*$", workflow) is not None, "the workflow must run on pull_request")
    require("pull_request_target" not in workflow, "the workflow must not use pull_request_target")
    require("secrets." not in workflow, "the workflow must not read repository secrets")
    require("macos-latest" in workflow and "ubuntu-latest" in workflow, "both runners must be named")
    require(re.search(r"(?m)^\s*(sleep|wait)\b", workflow) is None, "the workflow waits")
    proof = Path(__file__).read_text(encoding="utf-8")
    require(("time" + ".sleep") not in proof and ("asyncio" + ".sleep") not in proof, "the proof waits")
    require(not (ROOT / "tests").exists(), "this milestone has no unit tests")
    albums = (ROOT / "src" / "albums.py").read_text(encoding="utf-8")
    require("arrives in M1" in albums, "the M1 album seam is missing")
    allowed = {".py", ".json", ".yml", ".yaml", ".md", ".gitignore"}
    for path in ROOT.rglob("*"):
        if not path.is_file() or ".git" in path.parts or "__pycache__" in path.parts:
            continue
        if path.suffix not in allowed and path.name != "last-social":
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        blocked = ("-----BE" + "GIN ", "gh" + "p_", "github_" + "pat_")
        require(not any(needle in text for needle in blocked), f"{path} holds key material or a token")
    print("static checks passed", flush=True)
    print("node proof: macOS only. Released LastDB ships aarch64-apple-darwin "
          "(EdgeVector/lastdb #1985). This Ubuntu job does not run a node.", flush=True)


def main():
    if "--static" in sys.argv[1:]:
        compile_sources()
        return 0
    prove_node()
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (ProofError, OSError, subprocess.SubprocessError, json.JSONDecodeError, KeyError) as error:
        print(f"proof: {' '.join(str(error).split())}", file=sys.stderr)
        raise SystemExit(1)
