"""The `last-social` command grammar."""

import argparse

from schemas import SCHEMAS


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
    create.add_argument("--body", required=True, help="Post text")
    create.add_argument("--title", help="Optional title")
    create.add_argument("--kind", default="text", choices=("text", "photos", "album"),
                        help="Post kind. Default: text")

    feed = nouns.add_parser("feed", parents=[shared], help="Local feed, newest 30 posts")
    feed.add_argument("--db", required=True, help="Database name or id, for example family")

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
