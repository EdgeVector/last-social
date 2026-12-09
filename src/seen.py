"""When this device first saw each post, for the local feed order."""

from __future__ import annotations

import json
import os
from pathlib import Path
import tempfile

from errors import AppError
from posts import now


def store_path(client):
    if client.data is None:
        raise AppError(
            "LASTDB_APP_DATA is not set. Launch with lastdb app run so the feed "
            "can remember when this device first saw each post")
    return client.data / "feed-seen.json"


def load(client):
    path = store_path(client)
    if not path.exists():
        return {"id": None, "posts": {}}
    try:
        body = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise AppError(f"could not read the local feed state ({error})") from error
    posts = body.get("posts") if isinstance(body, dict) else None
    if not isinstance(posts, dict):
        raise AppError("the local feed state is not a post map")
    return {"id": body.get("id"), "posts": {key: value for key, value in posts.items()
                                             if isinstance(key, str) and isinstance(value, str)}}


def remember(saved, post_ids):
    """Stamp post ids this device has not seen. Returns post_id to first_seen_at."""
    posts = dict(saved["posts"])
    stamped = now()
    for post_id in post_ids:
        posts.setdefault(post_id, stamped)
    return posts


def save(client, feed_id, posts):
    path = store_path(client)
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps({"id": feed_id, "posts": posts}, sort_keys=True, separators=(",", ":")).encode()
    descriptor, temporary = tempfile.mkstemp(prefix="feed-seen.", dir=path.parent)
    try:
        os.write(descriptor, payload)
        os.fchmod(descriptor, 0o600)
        os.close(descriptor)
        descriptor = None
        os.replace(temporary, path)
    finally:
        if descriptor is not None:
            os.close(descriptor)
        if os.path.exists(temporary):
            os.unlink(temporary)
    path.chmod(0o600)
