"""Keyed reads and creates for the seven social schemas.

`post create` is the post command. The other five record shapes, and a post
with an album id, go through `record create` until M1 adds album and photo
commands. M1 keeps this writer and adds `album create` in albums.py.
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


def read_record(client, database, schema, key, range_key):
    schema = canonical_schema(schema)
    point_key = point(schema, key, range_key)
    item = {"database": database, "schema": schema, "key": point_key}
    result = client.read([item])[0]
    if not isinstance(result, dict):
        raise AppError("LastDB returned an invalid read result")
    if "error" in result:
        code, message = result["error"].get("code"), result["error"].get("message")
        raise AppError(message or code or "read failed")
    rows = result.get("records")
    if not isinstance(rows, list):
        raise AppError("LastDB returned a read result with no records")
    if not rows:
        raise AppError(f"no {schema} record at that key")
    row = rows[0]
    fields = row.get("record") if isinstance(row, dict) else None
    revision = row.get("revision") if isinstance(row, dict) else None
    if not isinstance(fields, dict) or not isinstance(revision, str) or not revision:
        raise AppError("LastDB returned an invalid record")
    shown = {"schema": schema, "key": point_key["hash"], "revision": revision, "record": fields}
    if "range" in point_key:
        shown["range"] = point_key["range"]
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


def create_record(client, database, schema, key, range_key, record):
    schema = canonical_schema(schema)
    point_key = point(schema, key, range_key)
    mutation = {
        "database": database,
        "schema": schema,
        "op": "create",
        "key": point_key,
        "record": record,
    }
    revision = client.write([mutation])[0]
    created = {"schema": schema, "key": point_key["hash"], "revision": revision}
    if "range" in point_key:
        created["range"] = point_key["range"]
    return created
