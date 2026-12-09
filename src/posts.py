"""Create one social/Post.

`--body` is the text. `--body-file` reads the same text from a UTF-8 file, for
a post that does not belong on the command line. Album posts are built in
albums.py.
"""

from __future__ import annotations

import os
from datetime import datetime, timezone
from pathlib import Path

from errors import AppError
from records import create_record
from schemas import POST, POST_KINDS

BODY_LIMIT = 32 * 1024


def now():
    moment = datetime.now(timezone.utc)
    return moment.strftime("%Y-%m-%dT%H:%M:%S.") + f"{moment.microsecond // 1000:03d}Z"


def uuid7():
    """A UUID version 7. The post hash is this id."""
    ms = int(datetime.now(timezone.utc).timestamp() * 1000) & ((1 << 48) - 1)
    rand_a = int.from_bytes(os.urandom(2), "big") & 0x0FFF
    rand_b = int.from_bytes(os.urandom(8), "big") & ((1 << 62) - 1)
    value = (ms << 80) | (0x7 << 76) | (rand_a << 64) | (0b10 << 62) | rand_b
    text = f"{value:032x}"
    return f"{text[:8]}-{text[8:12]}-{text[12:16]}-{text[16:20]}-{text[20:]}"


def read_body(body, body_file):
    if body is not None and body_file is not None:
        raise AppError("pass --body or --body-file, not both")
    if body_file is not None:
        path = Path(body_file)
        try:
            size = path.stat().st_size
        except OSError as error:
            raise AppError(f"could not read {body_file} ({error})") from error
        if size > BODY_LIMIT:
            raise AppError("a post body is at most 32 KiB")
        try:
            body = path.read_text(encoding="utf-8")
        except OSError as error:
            raise AppError(f"could not read {body_file} ({error})") from error
        except UnicodeError as error:
            raise AppError("a post body file is UTF-8") from error
    if not isinstance(body, str) or not body.strip():
        raise AppError("a post needs --body or --body-file")
    if len(body) > BODY_LIMIT:
        raise AppError("a post body is at most 32 KiB")
    return body


def create_post(client, database, body, title=None, kind="text", body_file=None):
    """Write one text, photos, or album post."""
    body = read_body(body, body_file)
    if kind not in POST_KINDS:
        raise AppError("kind is text, photos, or album")
    if title is None:
        title = ""
    if not isinstance(title, str) or len(title) > 512:
        raise AppError("a title is at most 512 characters")
    when = now()
    post_id = uuid7()
    record = {
        "title": title,
        "body": body,
        "kind": kind,
        "album_id": "",
        "created_at": when,
        "updated_at": when,
    }
    created = create_record(client, database, POST, post_id, None, record)
    return {"post_id": post_id, "revision": created["revision"], "created_at": when, "kind": kind}
