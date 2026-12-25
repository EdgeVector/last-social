"""The local feed: the posts in the store, newest 30.

Order is min(created_at, first_seen_at), then post_id, newest first.
first_seen_at is when this device first saw the post.
A created_at in the future does not sort ahead of that moment.
"""

from __future__ import annotations

from datetime import datetime, timezone

from albums import feed_thumbnails
from errors import AppError
from schemas import FEED_LIMIT, POST
from seen import load, remember, save
from threads import add_counts


def parse_time(value):
    if not isinstance(value, str) or not value:
        raise AppError("a post time is missing")
    text = value[:-1] + "+00:00" if value.endswith("Z") else value
    try:
        moment = datetime.fromisoformat(text)
    except ValueError as error:
        raise AppError(f"a post time is not RFC 3339 ({value})") from error
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=timezone.utc)
    return moment.astimezone(timezone.utc)


def key_id(key):
    if not isinstance(key, dict):
        raise AppError("LastDB returned a change with no key")
    digest = key.get("hash")
    if not isinstance(digest, str) or not digest:
        raise AppError("LastDB returned a change with no hash")
    return digest


def collect_changes(client, database, database_id):
    """Post ids from the store, plus the changes-feed id for this device.

    The changes list is numbered on this device's author stream. A restore
    starts a new stream, so that list does not contain posts the snapshot
    already held. A later write on the new stream still leaves those posts
    out. The posts in the feed are the key pages. The feed id is remembered
    so a replaced database is noticed.
    """
    saved = load(client, database_id)
    # Only the feed id is used. limit 0 returns the head and no entries.
    page = client.changes(database, after=0, schemas=[POST], limit=0)
    if not isinstance(page, dict):
        raise AppError("LastDB returned a changes page with no entries")
    page_id = page.get("id")
    if not isinstance(page_id, str) or not page_id:
        raise AppError("LastDB returned a changes page with no id")
    if not isinstance(page.get("head"), int) or not isinstance(page.get("through"), int):
        raise AppError("LastDB returned a changes page with no position")
    return saved, page_id, rebuild_keys(client, database)


def rebuild_keys(client, database):
    found = []
    cursor = None
    for _ in range(1000):
        item = {"database": database, "schema": POST, "kind": "key_list", "limit": 1000}
        if cursor:
            item["cursor"] = cursor
        page = client.read([item])[0]
        if not isinstance(page, dict) or page.get("kind") != "keys":
            raise AppError("LastDB could not list post keys")
        keys = page.get("keys")
        if not isinstance(keys, list):
            raise AppError("LastDB returned a key page with no keys")
        found.extend(key_id(key) for key in keys)
        nxt = page.get("next_cursor")
        if not nxt:
            return found
        if nxt == cursor:
            raise AppError("LastDB repeated the post key cursor")
        cursor = nxt
    raise AppError("the post key pages did not end")


def read_posts(client, database, post_ids):
    rows = []
    for start in range(0, len(post_ids), 64):
        batch = post_ids[start:start + 64]
        reads = [{"database": database, "schema": POST, "kind": "key", "key": {"hash": post_id}} for post_id in batch]
        for post_id, result in zip(batch, client.read(reads)):
            if not isinstance(result, dict) or result.get("kind") != "records":
                raise AppError("LastDB could not read the complete post batch")
            records = result.get("records")
            if not isinstance(records, list) or not records:
                continue
            record = records[0].get("record") if isinstance(records[0], dict) else None
            if isinstance(record, dict):
                rows.append((post_id, record))
    return rows


def sort_at(created_at, first_seen_at):
    return min(parse_time(created_at), parse_time(first_seen_at))


def page_of(posts, cursor, limit):
    if cursor:
        index = next((i for i, post in enumerate(posts) if post["post_id"] == cursor), None)
        if index is None:
            raise AppError("that feed cursor is not a post on this device")
        posts = posts[index + 1:]
    page = posts[:limit]
    next_cursor = page[-1]["post_id"] if len(posts) > limit else None
    return page, next_cursor


def load_feed(client, database, *, cursor=None, limit=FEED_LIMIT, thumbnail_data=False):
    database_id = client.database_id(database)
    saved, feed_id, post_ids = collect_changes(client, database_id, database_id)
    seen = remember(saved, post_ids)
    if seen != saved["posts"] or saved.get("id") != feed_id:
        save(client, database_id, feed_id, seen)
    posts = []
    for post_id, record in read_posts(client, database_id, post_ids):
        created_at = record.get("created_at")
        first_seen_at = seen.get(post_id)
        if not isinstance(created_at, str) or not isinstance(first_seen_at, str):
            continue
        kind = record.get("kind") or ""
        album_id = record.get("album_id") or ""
        post = {
            "post_id": post_id,
            "title": record.get("title") or "",
            "body": record.get("body") or "",
            "kind": kind,
            "album_id": album_id,
            "created_at": created_at,
            "first_seen_at": first_seen_at,
            "sort_at": sort_at(created_at, first_seen_at).strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
            "thumbnails": [],
        }
        posts.append(post)
    posts.sort(key=lambda post: (post["sort_at"], post["post_id"]), reverse=True)
    page, next_cursor = page_of(posts, cursor, limit)
    for post in page:
        if post["kind"] == "album" and post["album_id"]:
            post["thumbnails"] = feed_thumbnails(
                client, database_id, post["album_id"], data=thumbnail_data)
    add_counts(client, database_id, page)
    return {"posts": page, "next_cursor": next_cursor}
