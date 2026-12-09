"""The local feed: changes, then the records, newest 30.

Order is min(created_at, first_seen_at), then post_id, newest first.
first_seen_at is when this device first saw the post in the changes feed.
A created_at in the future does not sort ahead of that moment.
"""

from __future__ import annotations

from datetime import datetime, timezone

from errors import AppError
from schemas import FEED_LIMIT, POST
from seen import load, remember, save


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
    """Live post ids from the local changes feed. A gap rebuilds from key pages."""
    saved = load(client, database_id)
    after = 0
    feed_id = None
    live = {}
    pages = 0
    while pages < 1000:
        pages += 1
        page = client.changes(database, after=after, schemas=[POST])
        page_id = page.get("id")
        if page.get("gap") is True or (feed_id is not None and page_id != feed_id):
            return saved, page_id, rebuild_keys(client, database)
        if feed_id is None and saved.get("id") not in (None, page_id):
            return saved, page_id, rebuild_keys(client, database)
        feed_id = page_id
        changes = page.get("changes")
        if not isinstance(changes, list):
            raise AppError("LastDB returned a changes page with no entries")
        for change in changes:
            if not isinstance(change, dict) or change.get("schema") != POST:
                continue
            live[key_id(change.get("key"))] = change.get("deleted") is not True
        through = page.get("through")
        head = page.get("head")
        if not isinstance(through, int) or not isinstance(head, int):
            raise AppError("LastDB returned a changes page with no position")
        if not changes or through >= head:
            break
        if through <= after:
            raise AppError("the changes feed did not advance")
        after = through
    else:
        raise AppError("the changes feed did not reach its head")
    return saved, feed_id, [post_id for post_id, present in live.items() if present]


def rebuild_keys(client, database):
    found = []
    cursor = None
    for _ in range(1000):
        item = {"database": database, "schema": POST, "keys_only": True, "limit": 1000}
        if cursor:
            item["cursor"] = cursor
        page = client.read([item])[0]
        if not isinstance(page, dict) or "error" in page:
            raise AppError("LastDB could not list post keys")
        keys = page.get("keys")
        if not isinstance(keys, list):
            raise AppError("LastDB returned a key page with no keys")
        found.extend(key_id(key) for key in keys)
        nxt = page.get("next_cursor")
        if not nxt or nxt == cursor:
            return found
        cursor = nxt
    raise AppError("the post key pages did not end")


def read_posts(client, database, post_ids):
    rows = []
    for start in range(0, len(post_ids), 64):
        batch = post_ids[start:start + 64]
        reads = [{"database": database, "schema": POST, "key": {"hash": post_id}} for post_id in batch]
        for post_id, result in zip(batch, client.read(reads)):
            if not isinstance(result, dict) or "error" in result:
                continue
            records = result.get("records")
            if not isinstance(records, list) or not records:
                continue
            record = records[0].get("record") if isinstance(records[0], dict) else None
            if isinstance(record, dict):
                rows.append((post_id, record))
    return rows


def sort_at(created_at, first_seen_at):
    return min(parse_time(created_at), parse_time(first_seen_at))


def load_feed(client, database, *, limit=FEED_LIMIT):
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
        posts.append({
            "post_id": post_id,
            "title": record.get("title") or "",
            "body": record.get("body") or "",
            "kind": record.get("kind") or "",
            "created_at": created_at,
            "first_seen_at": first_seen_at,
            "sort_at": sort_at(created_at, first_seen_at).strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
        })
    posts.sort(key=lambda post: (post["sort_at"], post["post_id"]), reverse=True)
    return {"posts": posts[:limit]}
