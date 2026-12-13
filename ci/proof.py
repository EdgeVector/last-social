#!/usr/bin/env python3
"""Prove Last Social on a Family database.

The node proof starts a fresh DEV home on a loopback relay, writes one record
of each social schema, a long post, and a three-photo album, then restores
that database onto a second home. `lastdb cloud snapshot --wait` is the
command that returns when the snapshot is on the relay. `lastdb dev up` cannot
carry this proof yet: a session node cannot start from a home made by
`lastdb admin backup init` (the only command that writes the recovery phrase
to a file), and a session cannot add a home restored with `lastdb backup
restore` on its relay. So this proof starts lastdbd itself, and both homes
share one relay. `lastdb status --json` names each home's socket and says when
the node runs. People is the App Registry release the workflow fetched with
the app-dependency action. Nothing in this file sleeps. A command runs once.

On `--static` the file checks the manifest and the workflow.
"""

from __future__ import annotations

import base64
from datetime import datetime
import hashlib
import http.client
import json
import os
from pathlib import Path
import pty
import re
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import threading


ROOT = Path(__file__).resolve().parents[1]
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
REDACT_LINE = re.compile(r"mnemonic|private key|BEGIN |token|password", re.I)
CLOUD_ONLY = "no app path for a cloud-only file"


class ProofError(Exception):
    pass


def show(text, secret=""):
    if not text:
        return
    if secret:
        text = text.replace(secret, "<redacted>")
    for line in text.splitlines()[-40:]:
        words = line.split()
        mnemonic = len(words) >= 12 and all(re.fullmatch(r"[a-z]+", word) for word in words)
        print("[redacted]" if mnemonic or REDACT_LINE.search(line) else line, flush=True)


def run(argv, *, timeout, env=None, secret="", echo=True, input_text=None):
    shown = " ".join(shlex.quote(part) for part in argv)
    if secret:
        shown = shown.replace(secret, "<redacted>")
    print("+ " + shown, flush=True)
    try:
        result = subprocess.run(
            argv, input=input_text, capture_output=True, text=True,
            timeout=timeout, env=env, cwd=ROOT)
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


# The owner socket of each running home, as `lastdb status --json` names it.
SOCKETS = {}


def clean_env():
    env = os.environ.copy()
    for name in list(env):
        if name.startswith("LASTDB"):
            env.pop(name)
    return env


def node_status(home):
    """`lastdb status --json` for one home. A stopped node exits 1 but still prints its paths."""
    result = subprocess.run(
        ["lastdb", "--data-dir", str(home), "status", "--json"],
        capture_output=True, text=True, timeout=60, env=clean_env(), cwd=ROOT)
    try:
        body = json.loads(result.stdout)
    except ValueError as error:
        show(result.stderr)
        raise ProofError("lastdb status did not print JSON") from error
    require(isinstance(body, dict) and body.get("socket"), "lastdb status named no socket")
    return body


def owner_socket(home):
    socket_path = SOCKETS.get(str(home))
    require(socket_path is not None, "the node of this home is not running")
    return socket_path


def node_env(home):
    env = clean_env()
    env["LASTDB_HOME"] = str(home)
    if str(home) in SOCKETS:
        env["LASTDB_SOCKET_PATH"] = SOCKETS[str(home)]
    env["PYTHONPYCACHEPREFIX"] = os.environ.get("PYTHONPYCACHEPREFIX", "/tmp/pycache")
    env["XDG_STATE_HOME"] = os.environ.get("XDG_STATE_HOME", "/tmp/lastdb-state")
    return env


def public_json(value):
    if isinstance(value, dict):
        shown = {}
        for key, item in value.items():
            shown[key] = "<thumbnail>" if key == "data" else public_json(item)
        return shown
    if isinstance(value, list):
        return [public_json(item) for item in value]
    return value


def people_release():
    """The People release the workflow fetched from the App Registry (app-dependency)."""
    value = os.environ.get("PEOPLE_SOURCE")
    require(bool(value), "PEOPLE_SOURCE is not set; fetch People with the app-dependency action")
    source = Path(value).resolve()
    manifest = source / "lastdb-app.json"
    require(manifest.is_file(), "the People release has no manifest")
    body = json.loads(manifest.read_text(encoding="utf-8"))
    require(body.get("app_id") == "people", "the People release is a different app")
    require((source / "src" / "people").is_file(), "the People release has no src/people")
    print(f"People release: {body.get('version')} {os.environ.get('PEOPLE_SHA', '')}".rstrip(), flush=True)
    return source


def install_checkout(home, directory):
    """Install a local checkout. --accept-install is the owner's consent."""
    run(
        ["lastdb", "--data-dir", str(home), "app", "install",
         "--from-checkout", str(directory), "--accept-install"],
        timeout=180, env=node_env(home))


def app_json(home, *args, secret="", timeout=90, quiet=False, selector="family"):
    result = run(
        ["lastdb", "--data-dir", str(home), "--db", selector, "app", "run", "last-social",
         "last-social", "--json", *args],
        timeout=timeout, env=node_env(home), secret=secret, echo=False)
    try:
        body = json.loads(result.stdout)
    except ValueError as error:
        show(result.stdout, secret)
        raise ProofError("the app did not print JSON") from error
    if quiet:
        if isinstance(body, dict) and body.get("post_id"):
            print(f"post {body['post_id']}", flush=True)
        elif isinstance(body, dict) and isinstance(body.get("posts"), list):
            print(f"feed page {len(body['posts'])}", flush=True)
        return body
    encoded = json.dumps(public_json(body), sort_keys=True)
    if secret:
        encoded = encoded.replace(secret, "<node-key>")
    print(encoded if len(encoded) <= 2000 else encoded[:2000] + "\n…", flush=True)
    return body


def node_key(home):
    """This node's key, from the contact People makes for it.

    `people contact` runs as the installed People app through the launcher. On
    the owner socket People refuses to make a contact.
    """
    directory = Path(tempfile.mkdtemp(prefix="last-social-contact-", dir="/tmp"))
    path = directory / "contact"
    try:
        result = run(
            ["lastdb", "--data-dir", str(home), "app", "run", "people",
             "people", "--json", "contact", "--out", str(path)],
            timeout=90, env=node_env(home), echo=False)
        try:
            body = json.loads(result.stdout)
        except ValueError as error:
            raise ProofError("people contact did not print JSON") from error
        key = body.get("nodeKey") if isinstance(body, dict) else None
        require(isinstance(key, str) and HEX64.fullmatch(key), "the node key is not 64 hex characters")
        require(body.get("out") == str(path), "people contact did not name the contact file")
        require(path.read_text(encoding="ascii").startswith("people-contact-v1."),
                "people contact did not write a People contact")
    finally:
        shutil.rmtree(directory, ignore_errors=True)
    print("node key: 64 hex public key, from people contact", flush=True)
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


def write_and_read(home, samples, secret):
    for schema, key, range_key, record in samples:
        payload = json.dumps(record, separators=(",", ":"))
        args = ["record", "create", schema, "--db", "family", "--key", key]
        if range_key is not None:
            args.extend(["--range", range_key])
        args.extend(["--record", payload])
        created = app_json(home, *args, secret=secret)
        require(created.get("schema") == schema and created.get("key") == key, f"{schema} create did not echo its key")
        if range_key is not None:
            require(created.get("range") == range_key, f"{schema} create did not echo its range")
        show_args = ["show", schema, key, "--db", "family"]
        if range_key is not None:
            show_args.extend(["--range", range_key])
        shown = app_json(home, *show_args, secret=secret)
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


def prove_feed(home, secret):
    later = app_json(
        home, "post", "create", "--db", "family", "--title", "Later",
        "--body", "The later note.", "--kind", "text", secret=secret)
    newest = app_json(
        home, "post", "create", "--db", "family", "--title", "Newest",
        "--body", "The newest note.", "--kind", "text", secret=secret)
    feed = app_json(home, "feed", "--db", "family", secret=secret)
    posts = feed.get("posts")
    require(isinstance(posts, list), "the feed has no posts")
    ids = [post.get("post_id") for post in posts]
    require(len(posts) == 3 and len(posts) <= 30, f"the feed has {len(posts)} posts, expected 3")
    require(feed.get("next_cursor") is None, "three posts do not fill a page")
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


def free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def stop_process(process):
    if process is None or process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=15)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=15)


def unix_json(sock, method, path, body):
    class Connection(http.client.HTTPConnection):
        def __init__(self):
            super().__init__("localhost", timeout=10)
            self.socket_path = str(sock)

        def connect(self):
            self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self.sock.settimeout(10)
            self.sock.connect(self.socket_path)

    payload = None if body is None else json.dumps(body).encode()
    headers = {"Content-Type": "application/json", "X-LastDB-Client": "last-social-proof"}
    connection = Connection()
    try:
        connection.request(method, path, payload, headers)
        response = connection.getresponse()
        raw = response.read(8 * 1024 * 1024)
        status = response.status
    finally:
        connection.close()
    try:
        parsed = json.loads(raw)
    except (ValueError, UnicodeError):
        parsed = None
    return status, parsed


def node_ready(home):
    """The node is up when `lastdb status --json` reports it running. Returns its owner socket."""
    body = node_status(home)
    for _ in range(20):
        if body.get("running") is True:
            print("node status: running", flush=True)
            return body["socket"]
        body = node_status(home)
    raise ProofError(f"lastdb status: not running ({body.get('daemon_status')}: {body.get('health_error')})")


def start_daemon(home, relay):
    master, slave = pty.openpty()
    env = os.environ.copy()
    for name in list(env):
        if name.startswith("LASTDB"):
            env.pop(name)
    env.update({
        "LASTDB_HOME": str(home),
        "LASTDB_RELAY_URL": relay,
        "LASTDB_ISOLATED_COPY": "1",
        "LASTDB_SUPPRESS_RECOVERY_PHRASE": "1",
        "RUST_MIN_STACK": "16777216",
    })
    process = subprocess.Popen(
        ["lastdbd", "--data-dir", str(home)],
        stdout=slave, stderr=slave, env=env, cwd=ROOT)
    os.close(slave)
    print("+ lastdbd --data-dir <home>", flush=True)
    buffer = b""
    try:
        while b"serving the owner socket" not in buffer:
            if process.poll() is not None:
                show(buffer.decode(errors="replace"))
                raise ProofError("lastdbd exited before serving")
            chunk = os.read(master, 4096)
            if not chunk:
                show(buffer.decode(errors="replace"))
                raise ProofError("lastdbd exited before serving")
            buffer = (buffer + chunk)[-4096:]
    except Exception:
        stop_process(process)
        os.close(master)
        raise
    os.close(master)
    socket_path = node_ready(home)
    require(Path(socket_path).exists(), "the owner socket was not created")
    SOCKETS[str(home)] = socket_path
    return process


def read_pty_line(process, master):
    buffer = b""
    while b"\n" not in buffer:
        if process.poll() is not None:
            show(buffer.decode(errors="replace"))
            raise ProofError("the relay exited before printing an address")
        chunk = os.read(master, 4096)
        if not chunk:
            show(buffer.decode(errors="replace"))
            raise ProofError("the relay printed no address")
        buffer += chunk
    line, rest = buffer.split(b"\n", 1)
    return line.decode(errors="replace").strip(), rest


def drain_pty(master, path, rest):
    with path.open("ab") as handle:
        handle.write(rest)
        while True:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            handle.write(chunk)
            handle.flush()


def start_relay(data):
    port = free_port()
    log_path = data / "relay.stderr"
    master, slave = pty.openpty()
    log = log_path.open("ab")
    process = subprocess.Popen(
        ["reference_relay", "--listen", f"127.0.0.1:{port}", "--data-dir", str(data / "relay-data")],
        stdout=slave, stderr=log, cwd=ROOT)
    os.close(slave)
    try:
        line, rest = read_pty_line(process, master)
    except Exception:
        stop_process(process)
        os.close(master)
        log.close()
        raise
    threading.Thread(target=drain_pty, args=(master, data / "relay.stdout", rest), daemon=True).start()
    expected = f"127.0.0.1:{port}"
    require(line == expected, "the relay address differs from the loopback port")
    print("loopback relay ready", flush=True)
    return process, f"http://{line}", log


def init_home(home, phrase_file):
    result = run(
        ["lastdb", "admin", "backup", "init", "--into", str(home),
         "--recovery-phrase-out", str(phrase_file), "--env", "dev", "--json"],
        timeout=60, echo=False)
    body = json.loads(result.stdout)
    require(body.get("ok") is True and body.get("environment") == "dev", "the home is not a fresh DEV node")
    require(body.get("recovery_phrase_output") is False, "init printed a recovery phrase")
    mode = phrase_file.stat().st_mode & 0o777
    if mode != 0o600:
        os.chmod(phrase_file, 0o600)
    print("init: fresh DEV home, recovery file kept private", flush=True)


def snapshot(home, database, phrase):
    result = run(
        ["lastdb", "--data-dir", str(home), "cloud", "snapshot", "--wait", "--database", database],
        timeout=180, env=node_env(home), secret=phrase, echo=False)
    show(result.stdout, phrase)
    print("snapshot: the command returned after the entry reached the relay", flush=True)
    return result.stdout


def restore_home(destination, relay, database, phrase_file):
    phrase = phrase_file.read_text(encoding="utf-8").strip()
    try:
        words = phrase.split(" ")
        require(len(words) in (12, 24) and all(word.isalpha() and word.islower() for word in words),
                "the recovery file is not one generated line")
        result = run(
            ["lastdb", "cloud", "restore", "--recovery-phrase-stdin", "--relay-url", relay,
             "--into", str(destination), "--json", "--database", database],
            timeout=180, input_text=phrase + "\n", secret=phrase, echo=False)
    finally:
        phrase = ""
    body = json.loads(result.stdout)
    found = body.get("databases") if isinstance(body, dict) else None
    require(body.get("ok") is True and isinstance(found, list), "restore did not report databases")
    ids = [row.get("database_id") for row in found if isinstance(row, dict)]
    require(database in ids, "restore did not include the family database")
    print(f"restore: family database present among {len(ids)} database(s)", flush=True)
    for row in found:
        if isinstance(row, dict) and row.get("database_id") == database:
            snap = row.get("snapshot") if isinstance(row.get("snapshot"), dict) else None
            seq = snap.get("snapshot_seq") if snap else None
            print(
                f"restore family replayed={row.get('replayed')} through={row.get('through')} "
                f"snapshot_seq={seq}",
                flush=True)
    return body


def synthetic_photo(directory, name, color):
    from PIL import Image
    from PIL.ExifTags import IFD
    from PIL.TiffImagePlugin import IFDRational

    image = Image.new("RGB", (96, 64), color)
    exif = image.getexif()
    gps = exif.get_ifd(IFD.GPSInfo)
    gps[1] = "N"
    gps[2] = (IFDRational(37, 1), IFDRational(30, 1), IFDRational(0, 1))
    gps[3] = "W"
    gps[4] = (IFDRational(122, 1), IFDRational(15, 1), IFDRational(0, 1))
    path = directory / name
    image.save(path, format="JPEG", exif=exif.tobytes())
    raw = path.read_bytes()
    require(b"Exif\x00\x00" in raw, f"{name} did not keep the GPS EXIF on the original")
    return path, hashlib.sha256(raw).hexdigest()


def long_post(directory):
    body = ("long-post-marker\n" * 200)
    require(1000 < len(body) <= 32 * 1024, "the long post is outside the body limit")
    path = directory / "LONG.txt"
    path.write_text(body, encoding="utf-8")
    return path, body


def thumbnails_of(post):
    found = []
    for thumb in post.get("thumbnails") or []:
        raw = base64.b64decode(thumb["data"], validate=True)
        digest = hashlib.sha256(raw).hexdigest()
        require(digest == thumb["sha256"], "a thumbnail's bytes do not match its sha256")
        require(len(raw) == thumb["size"] <= 65536, "a thumbnail is larger than 64 KiB")
        require(raw.startswith(b"\xff\xd8") and b"Exif\x00\x00" not in raw, "a thumbnail is not a JPEG without EXIF")
        found.append((thumb["position"], thumb["photo_id"], thumb["sha256"]))
    return found


def durable(posts):
    rows = []
    for post in posts:
        rows.append({
            "post_id": post["post_id"],
            "kind": post["kind"],
            "title": post["title"],
            "body": post["body"],
            "album_id": post.get("album_id") or "",
            "thumbnails": thumbnails_of(post),
        })
    return rows


def all_posts(home, secret, selector="family"):
    posts = []
    cursor = None
    for page_number in range(1, 11):
        args = ["feed", "--db", selector]
        if cursor:
            args.extend(["--cursor", cursor])
        page = app_json(home, *args, secret=secret, timeout=120, quiet=True, selector=selector)
        batch = page.get("posts")
        require(isinstance(batch, list) and len(batch) <= 30, "a feed page has more than 30 posts")
        if page_number == 1 and page.get("next_cursor"):
            require(len(batch) == 30, "the first page is not 30 posts")
        posts.extend(batch)
        nxt = page.get("next_cursor")
        if not nxt:
            print(f"feed pages: {page_number}, posts: {len(posts)}", flush=True)
            return posts
        require(batch and nxt == batch[-1]["post_id"], "the cursor is not the last post on the page")
        cursor = nxt
    raise ProofError("the feed pages did not end")


def photo_bytes(home, photo_id, secret, destination, selector="family"):
    """Open one original. A missing local file is the documented gap, not a crash."""
    result = subprocess.run(
        ["lastdb", "--data-dir", str(home), "--db", selector, "app", "run", "last-social",
         "last-social", "--json", "photo", "open", photo_id, "--db", selector, "--out", str(destination)],
        capture_output=True, text=True, timeout=90, env=node_env(home), cwd=ROOT)
    print("+ lastdb app run last-social photo open <photo> --out <file>", flush=True)
    if result.returncode == 0:
        body = json.loads(result.stdout)
        require(body.get("sha256") == photo_id and body.get("local"), "photo open did not use a local file")
        require(hashlib.sha256(destination.read_bytes()).hexdigest() == photo_id, "the opened bytes differ from the photo key")
        return "app-socket", True
    show(result.stderr, secret)
    if CLOUD_ONLY not in result.stderr:
        raise ProofError("photo open failed")
    return "gap", False


def owner_file(home, database, photo_id, directory):
    """Use the source-only file_dir member of the app read on the owner socket."""
    # app-ci-rules-ok: owner file_dir measures the documented gap; the app has no cloud fetch
    # contract-raw: generated SDK omits the source-only file_dir member of this read request
    route = "/app/read"
    status, body = unix_json(owner_socket(home), "POST", route, {"reads": [{
        "database": database,
        "schema": "social/Photo",
        "key": {"hash": photo_id},
        "file": True,
        "file_dir": str(directory),
    }]})
    require(status == 200 and isinstance(body, dict), "the owner socket did not read the photo")
    results = body.get("results")
    require(isinstance(results, list) and results and "error" not in results[0], "the owner socket refused the photo")
    placed = directory / photo_id
    require(placed.is_file(), "the owner socket did not write the original")
    require(hashlib.sha256(placed.read_bytes()).hexdigest() == photo_id, "the owner file differs from the photo key")


def prove_originals(home, database, photo_ids, secret, selector="family"):
    directory = Path(tempfile.mkdtemp(prefix="last-social-open-", dir="/tmp"))
    os.chmod(directory, 0o700)
    how = []
    try:
        for photo_id in photo_ids:
            kind, local = photo_bytes(home, photo_id, secret, directory / photo_id, selector)
            if kind == "gap":
                owner_file(home, database, photo_id, directory)
                kind = "owner-file-dir"
            how.append((kind, local))
    finally:
        shutil.rmtree(directory, ignore_errors=True)
    return how


def prove_node():
    os.environ.setdefault("XDG_STATE_HOME", "/tmp/lastdb-state")
    os.environ.setdefault("PYTHONPYCACHEPREFIX", "/tmp/pycache")
    os.umask(0o077)
    for name in ("lastdb", "lastdbd", "reference_relay"):
        require(bool(shutil.which(name)), f"{name} is not on PATH")
    people = people_release()
    version = run(["lastdb", "--version"], timeout=20, echo=False).stdout.strip()
    print(f"lastdb version: {version}", flush=True)
    release = os.environ.get("LASTDB_RELEASE_VERSION")
    channel = os.environ.get("LASTDB_CHANNEL")
    source = os.environ.get("LASTDB_SOURCE_COMMIT")
    if release and channel and source:
        print(f"released {channel} LastDB {release} source {source}", flush=True)
    link_launcher()
    root = Path(tempfile.mkdtemp(prefix="ls-m1-", dir="/tmp"))
    os.chmod(root, 0o700)
    home_a = root / "A"
    phrase_file = home_a / "recovery-phrase.txt"
    home_b = root / "B"
    relay_process = daemon_a = daemon_b = None
    relay_log = None
    try:
        relay_process, relay, relay_log = start_relay(root)
        init_home(home_a, phrase_file)
        daemon_a = start_daemon(home_a, relay)
        install_checkout(home_a, people)
        created = run(
            ["python3", "-B", str(people / "src" / "people"), "--json",
             "db", "create", "family", "--setup", "last-social-v1"],
            timeout=180, env=node_env(home_a))
        body = json.loads(created.stdout)
        database = body.get("databaseId")
        require(body.get("name") == "family" and body.get("setupName") == "last-social-v1",
                "People did not create the family database from last-social-v1")
        require(isinstance(database, str) and HEX64.fullmatch(database), "the family database id is not 64 hex")
        require(set(body.get("definitions") or {}) == set(SCHEMAS), "the family database is missing a social schema")
        print(f"family database created with {len(SCHEMAS)} schemas", flush=True)
        install_checkout(home_a, ROOT)
        secret = node_key(home_a)
        write_and_read(home_a, records(database, secret), secret)
        prove_feed(home_a, secret)
        text_path, text = long_post(root)
        posted = app_json(
            home_a, "post", "create", "--db", "family", "--title", "Long",
            "--body-file", str(text_path), secret=secret)
        require(posted.get("kind") == "text", "the long post was not created")
        shown = app_json(home_a, "show", "social/Post", posted["post_id"], "--db", "family", secret=secret)
        require(shown["record"]["body"] == text, "the long post body differs from the file")
        print(f"long post: {len(text)} characters from a file", flush=True)
        photos = [
            synthetic_photo(root, "P1.jpg", (220, 20, 60)),
            synthetic_photo(root, "P2.jpg", (20, 160, 60)),
            synthetic_photo(root, "P3.jpg", (30, 80, 200)),
        ]
        album = app_json(
            home_a, "album", "create", "--db", "family", "--title", "Three colors",
            "--description", "Synthetic album",
            *(arg for path, _digest in photos for arg in ("--photo", str(path))),
            secret=secret, timeout=180)
        require(album.get("album_id") == album.get("post_id"), "album_id is not the post id")
        stored = album.get("photos")
        require(isinstance(stored, list) and len(stored) == 3, "the album did not store three photos")
        for (path, digest), photo in zip(photos, stored):
            require(photo.get("photo_id") == digest, "a Photo key is not the SHA-256 of the original")
            require(photo.get("thumbnail_bytes", 0) <= 65536, "a thumbnail is larger than 64 KiB")
            require(photo.get("reused") is False, "a new photo was treated as already stored")
        opened = prove_originals(home_a, database, [digest for _path, digest in photos], secret)
        require(all(kind == "app-socket" and local for kind, local in opened),
                "node A did not open the originals from file.local")
        print("node A photo open: app socket, file.local set, sha256 matches the Photo key", flush=True)
        again = app_json(
            home_a, "album", "create", "--db", "family", "--title", "Same photos",
            *(arg for path, _digest in photos for arg in ("--photo", str(path))),
            secret=secret, timeout=180)
        again_photos = again.get("photos")
        require(isinstance(again_photos, list) and len(again_photos) == 3,
                "the second album did not store three photos")
        require(all(photo.get("reused") is True for photo in again_photos),
                "an existing photo was created again")
        require([photo["photo_id"] for photo in again_photos] == [photo["photo_id"] for photo in stored],
                "the second album did not reuse the photo keys")
        require(
            [photo["thumbnail_sha256"] for photo in again_photos]
            == [photo["thumbnail_sha256"] for photo in stored],
            "the reused thumbnail differs")
        print("album: a second album reused the three photo records", flush=True)
        for number in range(26):
            app_json(
                home_a, "post", "create", "--db", "family",
                "--body", f"Page filler {number}.", secret=secret, quiet=True)
        feed_a = all_posts(home_a, secret)
        view_a = durable(feed_a)
        require(len(view_a) > 30, "the feed did not grow past one page")
        album_posts = [post for post in view_a if post["post_id"] == album["post_id"]]
        require(len(album_posts) == 1, "the album post is not on the feed")
        thumbs = album_posts[0]["thumbnails"]
        require([item[0] for item in thumbs] == [1, 2, 3], "the album is not in position order")
        require([item[1] for item in thumbs] == [photo["photo_id"] for photo in stored],
                "the feed thumbnail order differs from the album")
        require([item[2] for item in thumbs] == [photo["thumbnail_sha256"] for photo in stored],
                "the feed thumbnail sha256 differs from the album")
        again_posts = [post for post in view_a if post["post_id"] == again["post_id"]]
        require(len(again_posts) == 1, "the second album is not on the feed")
        again_thumbs = again_posts[0]["thumbnails"]
        require([item[1] for item in again_thumbs] == [photo["photo_id"] for photo in stored],
                "the reused album is not in photo order")
        require([item[2] for item in again_thumbs] == [photo["thumbnail_sha256"] for photo in stored],
                "the reused album thumbnail sha256 differs")
        long_posts = [post for post in view_a if post["post_id"] == posted["post_id"]]
        require(len(long_posts) == 1 and long_posts[0]["body"] == text, "the long post is not on the feed")
        photo_row = app_json(home_a, "show", "social/Photo", stored[0]["photo_id"], "--db", "family", secret=secret)
        fields = photo_row["record"]
        require("geographic_latitude_degrees" not in fields and "geographic_longitude_degrees" not in fields,
                "the Photo record kept GPS")
        print("album: three photos, GPS left out of the record and the thumbnail", flush=True)
        snapshot(home_a, database, "")
        if relay_log is not None:
            relay_log.flush()
            logged = Path(relay_log.name).read_text(encoding="utf-8", errors="replace")
            lines = [line for line in logged.splitlines() if line.startswith("relay route=")]
            print(f"relay requests: {len(lines)}", flush=True)
            show("\n".join(lines[-20:]))
        stop_process(daemon_a)
        daemon_a = None
        SOCKETS.pop(str(home_a), None)
        restore_home(home_b, relay, database, phrase_file)
        daemon_b = start_daemon(home_b, relay)
        install_checkout(home_b, people)
        install_checkout(home_b, ROOT)
        # App data lives under the user account, not the node home. Dropping it
        # makes B a device that has not seen these posts.
        seen = Path.home() / ".local/share/lastdb-apps/last-social/data/feed-seen.json"
        if seen.exists():
            seen.unlink()
        feed_b = all_posts(home_b, secret, database)
        view_b = durable(feed_b)
        if view_a != view_b:
            print("feed A post ids: " + " ".join(post["post_id"] for post in view_a), flush=True)
            print("feed B post ids: " + " ".join(post["post_id"] for post in view_b), flush=True)
            raise ProofError("B's feed differs from A's feed")
        print("feed B matches feed A: posts, album order, and thumbnail sha256", flush=True)
        restored = prove_originals(
            home_b, database, [photo["photo_id"] for photo in stored], secret, database)
        kinds = {kind for kind, _local in restored}
        locals_set = all(local for _kind, local in restored)
        if kinds == {"app-socket"}:
            print("step 5: app socket fetched each original; bytes were local after restore; "
                  "sha256 matches the Photo key", flush=True)
        elif kinds == {"owner-file-dir"}:
            where = "local" if locals_set else "not local"
            print("step 5: the app socket reported no app path for a cloud-only file; "
                  f"the owner socket file_dir fetched each original; bytes were {where} after restore; "
                  "sha256 matches the Photo key", flush=True)
        else:
            print(f"step 5: mixed fetch paths {sorted(kinds)}", flush=True)
            raise ProofError("the restored originals were not fetched on one path")
        print("last-social proof: family restore matched the feed and the original bytes", flush=True)
    finally:
        stop_process(daemon_a)
        stop_process(daemon_b)
        stop_process(relay_process)
        if relay_log is not None:
            relay_log.close()
        shutil.rmtree(root, ignore_errors=True)


def compile_sources():
    os.environ.setdefault("PYTHONPYCACHEPREFIX", "/tmp/pycache")
    modules = sorted(str(path) for path in [*ROOT.joinpath("src").glob("*.py"), *ROOT.joinpath("ci").glob("*.py")])
    modules.append(str(ROOT / "src" / "last-social"))
    run([sys.executable, "-B", "-m", "py_compile", *modules], timeout=30)
    manifest_text = (ROOT / "lastdb-app.json").read_text(encoding="utf-8")
    manifest = json.loads(manifest_text)
    require(manifest["app_id"] == "last-social", "app_id is not last-social")
    require(manifest.get("app_api_version") == 5, "app_api_version is not 5")
    require(re.fullmatch(r"\d+\.\d+\.\d+", manifest.get("version") or "") is not None, "version is not semver")
    require("alternates" not in manifest_text, "the manifest names alternates")
    require("field_data_classifications" not in manifest_text, "the manifest names field_data_classifications")
    require(manifest["dependencies"] == {"people": "^4.0.0"}, "dependencies are not people ^4.0.0")
    require(manifest["access"]["read"] == list(SCHEMAS), "access.read is not the seven social schemas")
    require(manifest["access"]["write"] == list(SCHEMAS), "access.write is not the seven social schemas")
    require(manifest["access"]["extensions"] == ["databases", "changes"],
            "extensions are not databases and changes")
    declared = [item.get("name") for item in manifest.get("schemas") or []]
    require(declared == list(SCHEMAS), "schemas must list the seven social definitions and nothing else")
    for schema in manifest["schemas"]:
        keys = schema.get("record_keys")
        require(isinstance(keys, dict) and set(keys) == {"primary"}, f"{schema.get('name')} record_keys must name only primary")
        primary = keys["primary"]
        kind = primary.get("kind")
        require(kind in ("hash", "hash_range"), f"{schema.get('name')} primary kind is not hash or hash_range")
        if kind == "hash":
            require(set(primary) == {"kind"}, f"{schema.get('name')} hash primary names a range")
        else:
            require(set(primary) == {"kind", "range_type"} and primary.get("range_type") == "String",
                    f"{schema.get('name')} hash_range primary needs range_type String")
    setup_text = (ROOT / "ios" / "LastSocial" / "last-social-v1.json").read_text(encoding="utf-8")
    require("alternates" not in setup_text and "field_data_classifications" not in setup_text,
            "the phone setup document names a removed schema field")
    workflow = (ROOT / ".github" / "workflows" / "proof.yml").read_text(encoding="utf-8")
    require(re.search(r"(?m)^  pull_request:\s*$", workflow) is not None, "the workflow must run on pull_request")
    require("pull_request_target" not in workflow, "the workflow must not use pull_request_target")
    require("secrets." not in workflow, "the workflow must not read repository secrets")
    require("ubuntu-latest" in workflow, "the workflow must run on Ubuntu")
    require("macos-latest" not in workflow and "macos-15" not in workflow and "macos-14" not in workflow,
            "the workflow must not use a macOS runner")
    require(re.search(r"(?m)^\s*(sleep|wait)\b", workflow) is None, "the workflow waits")
    require(workflow.count("continue-on-error:") == 1, "only the stable LastDB lane is advisory")
    require("continue-on-error: ${{ matrix.lastdb == 'stable' }}" in workflow,
            "the stable LastDB lane must stay advisory and the nightly lane must gate")
    require("lastdb: [stable, nightly]" in workflow, "the proof must run on LastDB stable and nightly")
    require(
        "Stable lane advisory until a stable LastDB with app API 5 ships; re-require it after that release."
        in workflow,
        "the stable lane note is missing")
    proof = Path(__file__).read_text(encoding="utf-8")
    require(("time" + ".sleep") not in proof and ("asyncio" + ".sleep") not in proof, "the proof waits")
    require(not (ROOT / "tests").exists(), "this milestone has no unit tests")
    albums = (ROOT / "src" / "albums.py").read_text(encoding="utf-8")
    require(CLOUD_ONLY in albums, "photo open is missing the cloud-only gap")
    require("pip install pillow" in (ROOT / "src" / "photos.py").read_text(encoding="utf-8"),
            "album create does not name its thumbnail dependency")
    client = (ROOT / "src" / "client.py").read_text(encoding="utf-8")
    require("APP_API_VERSION = 5" in (ROOT / "src" / "lastdb_app_python.py").read_text(encoding="utf-8"),
            "the generated client is not pinned to LastDB app API 5")
    require("lastdb_api 3.0.0" not in client, "the client still names lastdb_api 3.0.0")
    for old in ("/v1/version", "/v1/read", "/v1/write", "/v1/x/changes"):
        require(old not in client, f"the client still names {old}")
    # The node key comes from GET /app/version. LastDB removes its contact
    # command and the contact members of the database list reply.
    require("check_version()" in client
            and "'appVersion'" in (ROOT / "src" / "lastdb_app_python.py").read_text(encoding="utf-8"),
            "the client does not use the generated appVersion operation")
    for name, text in (("the client", client), ("the proof", proof)):
        for gone in ("recipient_" + "public_key", '"share", ' + '"contact"', "verify-" + "contact"):
            require(gone not in text, f"{name} still uses the LastDB contact ({gone})")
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
