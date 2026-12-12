"""Run one Last Social command."""

from albums import create_album, open_photo
from client import API_VERSION, APP_API_VERSION
from errors import AppError
from feed import load_feed
from posts import create_post
from records import create_record, load_record, read_record


REQUIRED_EXTENSIONS = ("databases", "changes", "mailbox")


def database_name(value):
    if not isinstance(value, str) or not value or len(value) > 128:
        raise AppError("name the database with --db")
    return value


def check(client):
    version = client.version()
    api = version.get("api_version")
    app_api = version.get("app_api_version")
    if (api, app_api) != (API_VERSION, APP_API_VERSION):
        raise AppError(
            f"Last Social requires LastDB API {API_VERSION} and app API {APP_API_VERSION}; "
            f"this node speaks API {api} and app API {app_api}")
    extensions = version.get("extensions")
    if not isinstance(extensions, list):
        raise AppError("LastDB did not list its app extensions")
    missing = [name for name in REQUIRED_EXTENSIONS if name not in extensions]
    if missing:
        raise AppError("this LastDB is missing the app extension " + ", ".join(missing))
    return {"ready": True, "app": "last-social", "extensions": list(REQUIRED_EXTENSIONS)}


def dispatch(client, args):
    if args.noun == "check":
        return check(client)
    database = database_name(args.db)
    if args.noun == "post":
        return create_post(
            client, database, args.body, title=args.title, kind=args.kind, body_file=args.body_file)
    if args.noun == "album":
        return create_album(client, database, args.title, args.photos, description=args.description)
    if args.noun == "photo":
        return open_photo(client, database, args.photo_id, out=args.out)
    if args.noun == "feed":
        return load_feed(client, database, cursor=args.cursor)
    if args.noun == "show":
        return read_record(client, database, args.schema, args.key, args.range)
    if args.noun == "record":
        return create_record(
            client, database, args.schema, args.key, args.range,
            load_record(args.record, args.record_file))
    raise AppError("unknown command")
