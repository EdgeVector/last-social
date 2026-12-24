"""Keyed reads and creates for the seven social schemas.

`post create` writes a post through `create_record`. `album create` writes
each photo through it, then sends the album, its items, and the album post as
one list of `create_mutation` results. A Photo create can attach the original
file and the thumbnail. `record create` stays the general writer.
"""

from __future__ import annotations

import json
from pathlib import Path

from errors import AppError
from schemas import HASH_RANGE, NAMESPACE, SCHEMAS


def canonical_schema(name):
    if not isinstance(name, str) or not name:
        raise AppError("name a social schema")
    schema = name if name.startswith(NAMESPACE) else NAMESPACE + name
    if schema not in SCHEMAS:
        raise AppError(f"{name} is not one of the seven social schemas")
    return schema


def point(schema, key, range_key):
    # Reaction hashes are `social/Post:` plus the post id, so a slash is allowed.
    if not isinstance(key, str) or not key or len(key) > 512 or any(ord(ch) < 32 for ch in key):
        raise AppError("a record key is one non-empty hash value")
    if schema in HASH_RANGE:
        if not isinstance(range_key, str) or not range_key or len(range_key) > 512:
            raise AppError(f"{schema} needs --range")
        return {"hash": key, "range": range_key}
    if range_key is not None:
        raise AppError(f"{schema} has no range key")
    return {"hash": key}


def read_result(client, item):
    return check_records_result(client.read([item])[0])


def check_records_result(result):
    if not isinstance(result, dict):
        raise AppError("LastDB returned an invalid read result")
    if result.get("kind") == "error":
        error = result["error"]
        message = error.get("message") if isinstance(error, dict) else None
        code = error.get("code") if isinstance(error, dict) else None
        raise AppError(message or code or "read failed")
    if result.get("kind") != "records":
        raise AppError("LastDB returned an unexpected read result")
    return result


def one_row(schema, result):
    rows = result.get("records")
    if not isinstance(rows, list):
        raise AppError("LastDB returned a read result with no records")
    if not rows:
        raise AppError(f"no {schema} record at that key")
    row = rows[0]
    if not isinstance(row, dict) or not {"key", "revision", "record", "file", "inline_file"} <= set(row):
        raise AppError("LastDB returned an invalid record")
    fields = row["record"]
    revision = row["revision"]
    if not isinstance(fields, dict) or not isinstance(revision, str) or not revision:
        raise AppError("LastDB returned an invalid record")
    return row


def read_points(client, database, schema, point_keys, *, batch=32):
    """One row or None for each key, in order. A batch is one read request.

    The batch is under the 64-read limit so that a page of records with inline
    thumbnails stays a few megabytes.
    """
    rows = []
    for start in range(0, len(point_keys), batch):
        items = [{"kind": "key", "database": database, "schema": schema, "key": key}
                 for key in point_keys[start:start + batch]]
        for result in client.read(items):
            check_records_result(result)
            rows.append(one_row(schema, result) if result.get("records") != [] else None)
    return rows


def read_point(client, database, schema, point_key, *, file=False):
    item = {"kind": "key", "database": database, "schema": schema, "key": point_key}
    if file:
        item["file"] = True
    return one_row(schema, read_result(client, item))


def read_range(client, database, schema, hash_key):
    """Every record under one hash. Pages follow the cursor. There is no sleep."""
    found = []
    cursor = None
    for _ in range(20):
        item = {"kind": "range", "database": database, "schema": schema,
                "range": {"kind": "all", "hash": hash_key}, "limit": 1000}
        if cursor:
            item["cursor"] = cursor
        result = read_result(client, item)
        rows = result.get("records")
        if not isinstance(rows, list):
            raise AppError("LastDB returned a range with no records")
        found.extend(rows)
        nxt = result.get("next_cursor")
        if not nxt:
            return found
        if nxt == cursor:
            raise AppError("LastDB repeated the range cursor")
        cursor = nxt
    raise AppError("the range pages did not end")


def read_record(client, database, schema, key, range_key):
    schema = canonical_schema(schema)
    point_key = point(schema, key, range_key)
    row = read_point(client, database, schema, point_key)
    fields = row["record"]
    shown = {"schema": schema, "key": point_key["hash"], "revision": row["revision"], "record": fields}
    if "range" in point_key:
        shown["range"] = point_key["range"]
    inline = row.get("inline_file")
    if isinstance(inline, dict):
        shown["inline_file"] = {
            "name": inline.get("name"),
            "media_type": inline.get("media_type"),
            "size": inline.get("size"),
            "sha256": inline.get("blob_id"),
        }
    return shown


def load_record(text, path):
    if path is not None:
        try:
            raw = Path(path).read_text(encoding="utf-8")
        except OSError as error:
            raise AppError(f"could not read {path} ({error})") from error
    else:
        raw = text
    try:
        record = json.loads(raw)
    except ValueError as error:
        raise AppError(f"the record is not JSON ({error})") from error
    if not isinstance(record, dict) or any(not isinstance(name, str) for name in record):
        raise AppError("a record is a JSON object")
    return record


def attachment(value, label):
    if value is None:
        return None
    path = value.get("path") if isinstance(value, dict) else None
    if not isinstance(path, str) or not path:
        raise AppError(f"a {label} needs a path")
    attached = {"path": path}
    for name in ("name", "media_type"):
        field = value.get(name)
        if isinstance(field, str) and field:
            attached[name] = field
    return attached


def create_mutation(schema, key, range_key, record, *, file=None, inline_file=None):
    """One create for a `write` mutation list."""
    schema = canonical_schema(schema)
    point_key = point(schema, key, range_key)
    mutation = {
        "schema": schema,
        "op": "create",
        "key": point_key,
        "record": record,
    }
    # The file path is how the node uploads the blob. The Photo record is
    # appended only after that upload is committed.
    attached = attachment(file, "file")
    if attached is not None:
        mutation["file"] = attached
    inline = attachment(inline_file, "inline file")
    if inline is not None:
        mutation["inline_file"] = inline
    return mutation


def create_record(client, database, schema, key, range_key, record, *, file=None, inline_file=None):
    mutation = create_mutation(schema, key, range_key, record, file=file, inline_file=inline_file)
    schema, point_key = mutation["schema"], mutation["key"]
    revision = client.write(database, [mutation])[0]
    created = {"schema": schema, "key": point_key["hash"], "revision": revision}
    if "range" in point_key:
        created["range"] = point_key["range"]
    return created
