"""When this device first saw each post, for one database's local feed.

Observations are stored by database id. Two databases can use the same post
key, and a shared map would clamp the second database to the first one's
observation time. The changes feed id stays inside that database's entry.
"""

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


def empty():
    return {"id": None, "posts": {}}


def load_all(client):
    path = store_path(client)
    if not path.exists():
        return {}
    try:
        body = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise AppError(f"could not read the local feed state ({error})") from error
    databases = body.get("databases") if isinstance(body, dict) else None
    if not isinstance(databases, dict):
        return {}
    loaded = {}
    for database_id, entry in databases.items():
        if not isinstance(database_id, str) or not database_id or not isinstance(entry, dict):
            continue
        posts = entry.get("posts")
        if not isinstance(posts, dict):
            continue
        feed_id = entry.get("id")
        loaded[database_id] = {
            "id": feed_id if isinstance(feed_id, str) else None,
            "posts": {key: value for key, value in posts.items()
                      if isinstance(key, str) and isinstance(value, str)},
        }
    return loaded


def load(client, database_id):
    return load_all(client).get(database_id, empty())


def remember(saved, post_ids):
    """Stamp post ids this device has not seen. Returns post_id to first_seen_at."""
    posts = dict(saved["posts"])
    stamped = now()
    for post_id in post_ids:
        posts.setdefault(post_id, stamped)
    return posts


def save(client, database_id, feed_id, posts):
    path = store_path(client)
    path.parent.mkdir(parents=True, exist_ok=True)
    stored = load_all(client)
    stored[database_id] = {"id": feed_id if isinstance(feed_id, str) else None, "posts": posts}
    payload = json.dumps({"databases": stored}, sort_keys=True, separators=(",", ":")).encode()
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
