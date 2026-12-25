"""Last Social's business adapter over the generated LastDB app API 6 client."""

from pathlib import Path
import os

from errors import AppError
from lastdb_app_python import (
    APP_API_VERSION,
    ApiError,
    ContractError,
    TransportError,
    connect,
)


class LastDBError(AppError):
    """A refusal returned by the generated LastDB app client."""

    def __init__(self, error):
        self.method = error.method
        self.path = error.path
        self.status = error.status
        self.body = error.envelope
        self.retry_after = error.retry_after
        details = self.body.get("error", {}) if isinstance(self.body, dict) else {}
        self.code = details.get("code") if isinstance(details, dict) else None
        self.detail = details.get("message") if isinstance(details, dict) else None
        self.index = details.get("index") if isinstance(details, dict) else None
        self.reason = details.get("reason") if isinstance(details, dict) else None
        self.error_detail = details.get("detail") if isinstance(details, dict) else None
        super().__init__(f"{self.method} {self.path} returned HTTP {self.status} ({self.detail or self.code})")


class Client:
    """Use only the launcher-provided app socket and generated operation ids."""

    def __init__(self):
        socket_path = os.environ.get("LASTDB_SOCKET_PATH")
        if not socket_path:
            raise AppError(
                "LASTDB_SOCKET_PATH is not set. Launch with "
                "`lastdb --db family app run last-social last-social ...` "
                "or `lastdb dev exec --as-app last-social owner -- last-social ...`"
            )
        self.socket = Path(socket_path)
        self.app_id = os.environ.get("LASTDB_APP") or "last-social"
        self.data = Path(os.environ["LASTDB_APP_DATA"]) if os.environ.get("LASTDB_APP_DATA") else None
        self._client = connect(socket_path=str(self.socket), app_id=self.app_id, timeout=30)
        self._version = None

    def call(self, operation_id, request=None):
        if self._version is None:
            self.version()
        try:
            return self._client.call(operation_id, request)
        except ApiError as error:
            raise LastDBError(error) from error
        except (ContractError, TransportError) as error:
            raise AppError(f"LastDB {operation_id} failed ({error})") from error

    def version(self):
        """Read the app version and require the client's exact API version."""
        try:
            if self._version is None:
                self._version = self._client.check_version()
            return self._version
        except ApiError as error:
            raise LastDBError(error) from error
        except (ContractError, TransportError) as error:
            raise AppError(f"LastDB app version check failed ({error})") from error

    def read(self, reads):
        results = self.call("read", {"reads": reads})["results"]
        if len(results) != len(reads):
            raise AppError("LastDB returned an incomplete read batch")
        return results

    def propose(self, database, mutations):
        """A write that may queue. Returns the reply: `applied`, or `pending` for a proposal."""
        reply = self.call("write", {"database": database, "mutations": mutations})
        if reply.get("status") not in ("applied", "pending"):
            raise AppError("LastDB returned a write reply with no known status")
        return reply

    def write(self, database, mutations):
        reply = self.call("write", {"database": database, "mutations": mutations})
        if reply.get("status") != "applied":
            raise AppError("LastDB queued this write; Last Social requires an applied write")
        return reply["revisions"]

    def changes(self, database, *, after, schemas, limit=500):
        return self.call("changes", {
            "after": after,
            "limit": limit,
            "schemas": list(schemas),
            "database": database,
        })

    def databases_list(self):
        return self.call("databases", {"action": "list"})

    def database_id(self, selector):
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

    def node_public_key(self):
        return self.version()["signer"]
