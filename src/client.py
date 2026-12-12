"""Last Social's connection to the app socket.

Record reads and writes use POST /v1/read and POST /v1/write. The local feed
uses POST /v1/x/changes. This node's public key is node_key of POST
/v1/x/mailbox action identity. The launcher sets LASTDB_SOCKET_PATH,
LASTDB_APP and LASTDB_APP_DATA. This client does not open the owner socket.

Every request and reply is a type of LastDB app API 2 (lastdb_api 2.0.0).
A refusal at any status is an ErrorEnvelope. ReadReply and WriteResult have
no ok member. A read item is a ReadRecordsPage, a ReadKeysPage, or an item
ErrorEnvelope.
"""

from __future__ import annotations

from contextlib import closing
import http.client
import json
import os
from pathlib import Path
import re
import socket

from errors import AppError


# lastdb_api 2.0.0 speaks one node API version (62) and app API 2. There is no range.
API_VERSION = 62
APP_API_VERSION = 2
RECORD_FIELDS = frozenset({"key", "revision", "record", "file", "inline_file"})
RECORD_OPTIONAL = frozenset({"created_by", "updated_by"})
HEX64 = re.compile(r"[0-9a-f]{64}")


class LastDBError(AppError):
    """A contract ErrorEnvelope: code, message, and optional index, reason, detail."""

    def __init__(self, method, path, status, body):
        self.method = method
        self.path = path
        self.status = status
        self.body = body
        error = body.get("error") if isinstance(body, dict) else None
        if not isinstance(error, dict):
            error = {}
        code = error.get("code")
        self.code = code if isinstance(code, str) else None
        message = error.get("message")
        self.detail = message if isinstance(message, str) and message else (self.code or "request failed")
        self.index = error.get("index")
        self.reason = error.get("reason")
        self.error_detail = error.get("detail") if isinstance(error.get("detail"), dict) else None
        super().__init__(f"{method} {path} returned HTTP {status} ({self.detail})")


class LocalConnection(http.client.HTTPConnection):
    def __init__(self, path, timeout=30):
        super().__init__("localhost", timeout=timeout)
        self.socket_path = str(path)

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.socket_path)


class Client:
    def __init__(self):
        configured = os.environ.get("LASTDB_SOCKET_PATH")
        if not configured:
            raise AppError(
                "LASTDB_SOCKET_PATH is not set. Launch with "
                "`lastdb --db family app run last-social last-social ...` "
                "or `lastdb dev exec --as-app last-social owner -- last-social ...`")
        self.socket = Path(configured)
        self.app_id = os.environ.get("LASTDB_APP") or "last-social"
        self.data = Path(os.environ["LASTDB_APP_DATA"]) if os.environ.get("LASTDB_APP_DATA") else None

    def call(self, method, path, body=None, *, expect_ok=True):
        payload = None if body is None else json.dumps(body, separators=(",", ":")).encode()
        headers = {"X-LastDB-Client": "last-social", "Content-Type": "application/json"}
        if path.startswith("/v1/"):
            headers["X-LastDB-App"] = self.app_id
        try:
            with closing(LocalConnection(self.socket)) as connection:
                connection.request(method, path, payload, headers)
                with connection.getresponse() as response:
                    raw = response.read(8 * 1024 * 1024 + 1)
                    status = response.status
        except OSError as error:
            raise AppError(f"could not reach LastDB at {self.socket} ({error})") from error
        if len(raw) > 8 * 1024 * 1024:
            raise AppError("LastDB reply exceeds the response limit")
        try:
            result = json.loads(raw)
        except (ValueError, UnicodeError):
            result = raw.decode(errors="replace").strip()
        if status != 200 or not isinstance(result, dict) or (expect_ok and result.get("ok") is not True):
            raise LastDBError(method, path, status, result)
        return result

    def version(self):
        """GET /api/version. The reply is a VersionReply, including app_api_version."""
        body = self.call("GET", "/api/version")
        if set(body) != {"ok", "api_version", "build", "capabilities", "extensions", "instance_id", "app_api_version"}:
            raise AppError("LastDB returned an invalid VersionReply")
        if (type(body.get("api_version")) is not int or type(body.get("app_api_version")) is not int
                or not isinstance(body.get("build"), str) or not isinstance(body.get("instance_id"), str)
                or not isinstance(body.get("capabilities"), dict) or not isinstance(body.get("extensions"), list)):
            raise AppError("LastDB returned an invalid VersionReply")
        return body

    def read(self, reads):
        if not 1 <= len(reads) <= 64:
            raise AppError("a read holds 1 to 64 items")
        body = self.call("POST", "/v1/read", {"reads": reads}, expect_ok=False)
        results = body.get("results")
        if set(body) != {"results"} or not isinstance(results, list) or len(results) != len(reads):
            raise AppError("LastDB returned an incomplete read")
        return [read_page(item) for item in results]

    def write(self, mutations):
        if not mutations:
            raise AppError("a write holds at least one mutation")
        body = self.call("POST", "/v1/write", {"mutations": mutations}, expect_ok=False)
        revisions = body.get("revisions")
        if (set(body) != {"status", "written", "revisions"}
                or body.get("status") != "applied" or body.get("written") != len(mutations)
                or not isinstance(revisions, list) or len(revisions) != len(mutations)
                or any(not isinstance(item, str) or not item for item in revisions)):
            raise AppError("LastDB returned an incomplete write")
        return revisions

    def changes(self, database, *, after, schemas, limit=500):
        body = {"after": after, "limit": limit, "schemas": list(schemas), "database": database}
        page = self.call("POST", "/v1/x/changes", body, expect_ok=False)
        if (not isinstance(page, dict)
                or set(page) != {"id", "head", "through", "gap", "changes"}
                or not isinstance(page.get("id"), str) or not page["id"]
                or type(page.get("head")) is not int or type(page.get("through")) is not int
                or type(page.get("gap")) is not bool or not isinstance(page.get("changes"), list)):
            raise AppError("LastDB returned a changes page with no position")
        for entry in page["changes"]:
            if (not isinstance(entry, dict) or set(entry) != {"seq", "schema", "key", "deleted"}
                    or type(entry.get("seq")) is not int or not isinstance(entry.get("schema"), str)
                    or type(entry.get("deleted")) is not bool):
                raise AppError("LastDB returned a changes page with no entries")
            require_key(entry["key"])
        return page

    def databases_list(self):
        """POST /v1/x/databases action list. The reply is a DatabasesListReply.

        This client reads user_hash and databases. It reads no other member of
        the reply, so it does not name or check one.
        """
        body = self.call("POST", "/v1/x/databases", {"action": "list"})
        rows = body.get("databases")
        if (not isinstance(body.get("user_hash"), str) or not body["user_hash"]
                or not isinstance(rows, list)):
            raise AppError("LastDB did not list databases")
        for row in rows:
            if not isinstance(row, dict) or not {"id", "name", "state"} <= set(row):
                raise AppError("LastDB did not list databases")
            if not isinstance(row["id"], str) or not row["id"]:
                raise AppError("LastDB did not list databases")
            if row["name"] is not None and not isinstance(row["name"], str):
                raise AppError("LastDB did not list databases")
        return body

    def database_id(self, selector):
        """The stable id of a database named or already identified by `selector`."""
        rows = self.databases_list()["databases"]
        named = None
        for row in rows:
            ident = row["id"]
            if ident == selector:
                return ident
            if row.get("name") == selector:
                named = ident
        if named:
            return named
        raise AppError(f"no database named {selector}")

    def mailbox_identity(self):
        """POST /v1/x/mailbox action identity. The reply is a MailboxIdentityReply."""
        body = self.call("POST", "/v1/x/mailbox", {"action": "identity"})
        if (set(body) != {"ok", "node_key", "encryption_key", "device_id", "environment"}
                or body.get("environment") not in ("dev", "prod")
                or any(not isinstance(body.get(name), str) or HEX64.fullmatch(body[name]) is None
                       for name in ("node_key", "encryption_key", "device_id"))):
            raise AppError("LastDB returned an invalid mailbox identity")
        return body

    def node_public_key(self):
        """This node's public key: node_key of the mailbox identity on the app socket."""
        return self.mailbox_identity()["node_key"]


def nullable_str(value):
    return value is None or isinstance(value, str)


def require_key(key):
    """A reply Key: hash and range, each a string or null."""
    if not isinstance(key, dict) or set(key) != {"hash", "range"}:
        raise AppError("LastDB returned an invalid key")
    if not nullable_str(key["hash"]) or not nullable_str(key["range"]):
        raise AppError("LastDB returned an invalid key")


def require_file(info):
    if info is None:
        return
    if not isinstance(info, dict) or not {"name", "media_type", "size", "local"} <= set(info):
        raise AppError("LastDB returned an invalid record")
    if (not nullable_str(info["name"]) or not nullable_str(info["media_type"])
            or not nullable_str(info["local"]) or type(info["size"]) is not int):
        raise AppError("LastDB returned an invalid record")
    if "path" in info and not nullable_str(info["path"]):
        raise AppError("LastDB returned an invalid record")


def require_inline(info):
    if info is None:
        return
    if not isinstance(info, dict) or set(info) != {"name", "media_type", "size", "sha256", "data"}:
        raise AppError("LastDB returned an invalid record")
    if (not nullable_str(info["name"]) or not nullable_str(info["media_type"])
            or type(info["size"]) is not int or not isinstance(info["sha256"], str)
            or not isinstance(info["data"], str)):
        raise AppError("LastDB returned an invalid record")


def require_record(row):
    """A contract Record. file and inline_file are present, and null when absent."""
    if (not isinstance(row, dict) or not RECORD_FIELDS <= set(row)
            or not set(row) <= RECORD_FIELDS | RECORD_OPTIONAL):
        raise AppError("LastDB returned an invalid record")
    if not isinstance(row["revision"], str) or not row["revision"] or not isinstance(row["record"], dict):
        raise AppError("LastDB returned an invalid record")
    require_key(row["key"])
    require_file(row["file"])
    require_inline(row["inline_file"])
    for name in RECORD_OPTIONAL:
        if name in row and (not isinstance(row[name], str) or not row[name]):
            raise AppError("LastDB returned an invalid record")


def read_page(item):
    """One ReadResult: a records page, a keys page, or an item ErrorEnvelope."""
    if not isinstance(item, dict):
        raise AppError("LastDB returned an invalid read result")
    if set(item) == {"error"}:
        error = item["error"]
        code = error.get("code") if isinstance(error, dict) else None
        message = error.get("message") if isinstance(error, dict) else None
        if not isinstance(code, str) or not isinstance(message, str):
            raise AppError("LastDB returned an invalid read result")
        return item
    if "next_cursor" not in item or not nullable_str(item.get("next_cursor")):
        raise AppError("LastDB returned an invalid read cursor")
    if set(item) == {"records", "next_cursor"} and isinstance(item["records"], list):
        for row in item["records"]:
            require_record(row)
        return item
    if set(item) == {"keys", "next_cursor"} and isinstance(item["keys"], list):
        for key in item["keys"]:
            require_key(key)
        return item
    raise AppError("LastDB returned a read result that is not a ReadRecordsPage or ReadKeysPage")
