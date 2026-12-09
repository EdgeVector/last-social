"""Last Social's connection to the app socket.

Record reads and writes use POST /v1/read and POST /v1/write. The local feed
uses POST /v1/x/changes. The launcher sets LASTDB_SOCKET_PATH, LASTDB_APP and
LASTDB_APP_DATA. This client does not open the owner socket.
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


class LastDBError(AppError):
    def __init__(self, method, path, status, body):
        self.method = method
        self.path = path
        self.status = status
        self.body = body
        self.code, detail = error_detail(body)
        self.detail = detail if detail is not None else "request failed"
        super().__init__(f"{method} {path} returned HTTP {status} ({self.detail})")


def error_detail(body):
    if not isinstance(body, dict):
        return None, None
    error = body.get("error")
    if isinstance(error, dict):
        return error.get("code"), error.get("message") or error.get("code")
    if isinstance(error, str):
        return error, error
    return None, None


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
        return self.call("GET", "/api/version")

    def read(self, reads):
        if not 1 <= len(reads) <= 64:
            raise AppError("a read holds 1 to 64 items")
        body = self.call("POST", "/v1/read", {"reads": reads}, expect_ok=False)
        results = body.get("results")
        if not isinstance(results, list) or len(results) != len(reads):
            raise AppError("LastDB returned an incomplete read")
        return results

    def write(self, mutations):
        if not mutations:
            raise AppError("a write holds at least one mutation")
        body = self.call("POST", "/v1/write", {"mutations": mutations}, expect_ok=False)
        if body.get("status") != "applied" or body.get("written") != len(mutations):
            raise AppError("LastDB did not apply the write on this node")
        revisions = body.get("revisions")
        if (not isinstance(revisions, list) or len(revisions) != len(mutations)
                or any(not isinstance(item, str) or not item for item in revisions)):
            raise AppError("LastDB returned an incomplete write")
        return revisions

    def changes(self, database, *, after, schemas, limit=500):
        body = {"after": after, "limit": limit, "schemas": list(schemas), "database": database}
        return self.call("POST", "/v1/x/changes", body, expect_ok=False)

    def database_id(self, selector):
        """The stable id of a database named or already identified by `selector`."""
        body = self.call("POST", "/v1/x/databases", {"action": "list"}, expect_ok=False)
        rows = body.get("databases")
        if not isinstance(rows, list):
            raise AppError("LastDB did not list databases")
        named = None
        for row in rows:
            if not isinstance(row, dict):
                continue
            ident = row.get("id")
            if not isinstance(ident, str) or not ident:
                continue
            if ident == selector:
                return ident
            if row.get("name") == selector:
                named = ident
        if named:
            return named
        raise AppError(f"no database named {selector}")

    def node_public_key(self):
        """This node's public key, from the databases list on the app socket."""
        body = self.call("POST", "/v1/x/databases", {"action": "list"}, expect_ok=False)
        key = body.get("recipient_public_key")
        if not isinstance(key, str) or re.fullmatch(r"[0-9a-f]{64}", key) is None:
            raise AppError("LastDB did not return this node's public key")
        return key
