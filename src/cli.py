"""The `last-social` command grammar."""

import argparse

from schemas import REACTION_KINDS, SCHEMAS


def parser():
    command = argparse.ArgumentParser(
        prog="last-social",
        description="Read and write a Family database on the LastDB app socket.")
    command.add_argument("--json", action="store_true", help="Print JSON. This is the default when piped")
    shared = argparse.ArgumentParser(add_help=False)
    shared.add_argument("--json", action="store_true", default=argparse.SUPPRESS, help=argparse.SUPPRESS)
    nouns = command.add_subparsers(dest="noun", required=True, metavar="COMMAND")

    nouns.add_parser("check", parents=[shared], help="Check that this app socket offers the databases and changes extensions")

    post = nouns.add_parser("post", help="Posts").add_subparsers(dest="verb", required=True, metavar="VERB")
    create = post.add_parser("create", parents=[shared], help="Create one post")
    create.add_argument("--db", required=True, help="Database name or id, for example family")
    body = create.add_mutually_exclusive_group(required=True)
    body.add_argument("--body", help="Post text")
    body.add_argument("--body-file", help="UTF-8 file of post text, at most 32 KiB")
    create.add_argument("--title", help="Optional title")
    create.add_argument("--kind", default="text", choices=("text", "photos", "album"),
                        help="Post kind. Default: text")

    album = nouns.add_parser("album", help="Albums").add_subparsers(dest="verb", required=True, metavar="VERB")
    album_create = album.add_parser("create", parents=[shared], help="Create an album, its photos, and a post")
    album_create.add_argument("--db", required=True, help="Database name or id, for example family")
    album_create.add_argument("--title", required=True, help="Album title")
    album_create.add_argument("--description", default="", help="Album description")
    album_create.add_argument("--photo", action="append", required=True, dest="photos",
                              help="Path of an original photo. Repeat for each photo")

    photo = nouns.add_parser("photo", help="Photos").add_subparsers(dest="verb", required=True, metavar="VERB")
    photo_open = photo.add_parser("open", parents=[shared], help="Copy an original photo from this device")
    photo_open.add_argument("photo_id", help="SHA-256 of the original bytes")
    photo_open.add_argument("--db", required=True, help="Database name or id, for example family")
    photo_open.add_argument("--out", help="Where to write the original bytes")

    feed = nouns.add_parser("feed", parents=[shared], help="Local feed, 30 posts per page")
    feed.add_argument("--db", required=True, help="Database name or id, for example family")
    feed.add_argument("--cursor", help="Post id of the last post on the previous page")
    feed.add_argument("--thumbnail-data", action="store_true",
                      help="Include each thumbnail's base64 bytes. Left out by default")

    comment = nouns.add_parser("comment", help="Comments on a post").add_subparsers(
        dest="verb", required=True, metavar="VERB")
    comment_add = comment.add_parser("add", parents=[shared], help="Comment on one post")
    comment_add.add_argument("post_id", help="Post id from the feed")
    comment_add.add_argument("--db", required=True, help="Database name or id, for example family")
    comment_add.add_argument("--text", required=True, help="Comment text")
    comment_list = comment.add_parser("list", parents=[shared], help="List the comments on one post, oldest first")
    comment_list.add_argument("post_id", help="Post id from the feed")
    comment_list.add_argument("--db", required=True, help="Database name or id, for example family")

    reaction = nouns.add_parser("react", parents=[shared], help="Set this node's reaction to one post")
    reaction.add_argument("post_id", help="Post id from the feed")
    reaction.add_argument("kind", choices=REACTION_KINDS, help="One reaction per person. A new kind replaces the old")
    reaction.add_argument("--db", required=True, help="Database name or id, for example family")

    show = nouns.add_parser("show", parents=[shared], help="Read one record by schema and key")
    show.add_argument("schema", help="social/Post or Post. One of: " + ", ".join(SCHEMAS))
    show.add_argument("key", help="Hash key")
    show.add_argument("--db", required=True, help="Database name or id, for example family")
    show.add_argument("--range", help="Range key for AlbumItem, Comment, and Reaction")

    record = nouns.add_parser("record", help="Write one record of a social schema").add_subparsers(
        dest="verb", required=True, metavar="VERB")
    put = record.add_parser("create", parents=[shared], help="Create one record. M1 album and photo commands use this writer")
    put.add_argument("schema", help="One of the seven social schemas")
    put.add_argument("--db", required=True, help="Database name or id, for example family")
    put.add_argument("--key", required=True, help="Hash key")
    put.add_argument("--range", help="Range key for AlbumItem, Comment, and Reaction")
    source = put.add_mutually_exclusive_group(required=True)
    source.add_argument("--record", help="Record JSON object")
    source.add_argument("--record-file", help="File containing the record JSON object")
    return command
