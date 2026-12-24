"""Comments and reactions on a post.

The keys are the ones the phone app reads (`ios/LastSocial/Feed.swift`). The
hash of a Comment or a Reaction is `social/Post:` plus the post id. A comment's
range is a UUID v7. A reaction's range is the reactor's node key, so each
person has one reaction per post.

In a database that another node owns, a comment or a reaction is a proposal.
The command reports it as `pending`: the owner's node publishes it later.
"""

from __future__ import annotations

from errors import AppError
from posts import now, uuid7
from records import check_records_result, create_mutation, read_point, read_range, read_result
from schemas import COMMENT, POST, REACTION, REACTION_KINDS

COMMENT_LIMIT = 32 * 1024
READ_BATCH = 64


def target_hash(post_id):
    return POST + ":" + post_id


def post_target(client, database, post_id):
    """The database id and the `target` value for a post that exists here."""
    database_id = client.database_id(database)
    read_point(client, database_id, POST, {"hash": post_id})
    return database_id, {"database": database_id, "schema": POST, "key": post_id}


def outcome(client, database, mutation):
    reply = client.propose(database, [mutation])
    if reply["status"] == "pending":
        return {"status": "pending", "mutation_id": reply.get("mutation_id")}
    return {"status": "applied", "revision": reply["revisions"][0]}


def add_comment(client, database, post_id, text):
    text = text.strip() if isinstance(text, str) else ""
    if not text or len(text) > COMMENT_LIMIT:
        raise AppError("a comment has text of at most 32 KiB")
    database_id, target = post_target(client, database, post_id)
    range_key = uuid7()
    record = {
        "target": target,
        "author_id": client.node_public_key(),
        "social_comment_text": text,
        "created_at": now(),
    }
    mutation = create_mutation(COMMENT, target_hash(post_id), range_key, record)
    return {"post_id": post_id, "range": range_key, **outcome(client, database_id, mutation)}


def list_comments(client, database, post_id):
    database_id, _target = post_target(client, database, post_id)
    comments = []
    for row in read_range(client, database_id, COMMENT, target_hash(post_id)):
        key = row.get("key") if isinstance(row, dict) else None
        record = row.get("record") if isinstance(row, dict) else None
        if not isinstance(key, dict) or not isinstance(record, dict):
            raise AppError("LastDB returned an invalid comment")
        comments.append({
            "range": key.get("range") or "",
            "author_id": record.get("author_id") or "",
            "text": record.get("social_comment_text") or "",
            "created_at": record.get("created_at") or "",
        })
    comments.sort(key=lambda comment: comment["range"])
    return {"post_id": post_id, "comments": comments}


def react(client, database, post_id, kind):
    if kind not in REACTION_KINDS:
        raise AppError("a reaction is one of " + ", ".join(REACTION_KINDS))
    database_id, target = post_target(client, database, post_id)
    point_key = {"hash": target_hash(post_id), "range": client.node_public_key()}
    existing = read_result(
        client, {"kind": "key", "database": database_id, "schema": REACTION, "key": point_key}
    ).get("records")
    shown = {"post_id": post_id, "kind": kind}
    record = {"target": target, "kind": kind, "created_at": now()}
    if not existing:
        mutation = create_mutation(REACTION, point_key["hash"], point_key["range"], record)
    else:
        current = existing[0]
        revision = current.get("revision")
        if current.get("record", {}).get("kind") == kind:
            return {**shown, "status": "unchanged", "revision": revision}
        mutation = {"schema": REACTION, "op": "replace", "key": point_key,
                    "record": record, "revision": revision}
    return {**shown, **outcome(client, database_id, mutation)}


def read_ranges(client, database, wanted):
    """Every record under each (schema, hash), in order. One request holds 64 ranges."""
    found = [[] for _ in wanted]
    pending = [(index, None) for index in range(len(wanted))]
    for _ in range(20):
        following = []
        for start in range(0, len(pending), READ_BATCH):
            batch = pending[start:start + READ_BATCH]
            items = []
            for index, cursor in batch:
                schema, hash_key = wanted[index]
                item = {"kind": "range", "database": database, "schema": schema,
                        "range": {"kind": "all", "hash": hash_key}, "limit": 1000}
                if cursor:
                    item["cursor"] = cursor
                items.append(item)
            for (index, cursor), result in zip(batch, client.read(items)):
                rows = check_records_result(result).get("records")
                if not isinstance(rows, list):
                    raise AppError("LastDB returned a range with no records")
                found[index].extend(rows)
                nxt = result.get("next_cursor")
                if nxt:
                    if nxt == cursor:
                        raise AppError("LastDB repeated the range cursor")
                    following.append((index, nxt))
        if not following:
            return found
        pending = following
    raise AppError("the range pages did not end")


def add_counts(client, database, posts):
    """Put `comment_count` and `reaction_counts` on each post of one feed page."""
    wanted = [(schema, target_hash(post["post_id"])) for post in posts for schema in (COMMENT, REACTION)]
    found = read_ranges(client, database, wanted)
    for number, post in enumerate(posts):
        counts = {}
        for row in found[2 * number + 1]:
            record = row.get("record") if isinstance(row, dict) else None
            kind = record.get("kind") if isinstance(record, dict) else None
            if isinstance(kind, str):
                counts[kind] = counts.get(kind, 0) + 1
        post["comment_count"] = len(found[2 * number])
        post["reaction_counts"] = counts
