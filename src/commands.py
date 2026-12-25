"""Run one Last Social command."""

from albums import create_album, open_photo
from errors import AppError
from feed import load_feed
from posts import create_post
from records import create_record, load_record, read_record
from threads import add_comment, list_comments, react


REQUIRED_EXTENSIONS = ("databases", "changes")


def database_name(value):
    if not isinstance(value, str) or not value or len(value) > 128:
        raise AppError("name the database with --db")
    return value


def check(client):
    features = client.call("appFeatures")
    operations = features.get("operations")
    if not isinstance(operations, list):
        raise AppError("LastDB did not list its app operations")
    missing = [name for name in REQUIRED_EXTENSIONS if name not in operations]
    if missing:
        raise AppError("this LastDB is missing the app operation " + ", ".join(missing))
    return {"ready": True, "app": "last-social", "operations": list(REQUIRED_EXTENSIONS),
            "signer": client.node_public_key()}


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
        return load_feed(client, database, cursor=args.cursor, thumbnail_data=args.thumbnail_data)
    if args.noun == "comment":
        if args.verb == "add":
            return add_comment(client, database, args.post_id, args.text)
        return list_comments(client, database, args.post_id)
    if args.noun == "react":
        return react(client, database, args.post_id, args.kind)
    if args.noun == "show":
        return read_record(client, database, args.schema, args.key, args.range)
    if args.noun == "record":
        return create_record(
            client, database, args.schema, args.key, args.range,
            load_record(args.record, args.record_file))
    raise AppError("unknown command")
