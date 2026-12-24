"""Print a command result as JSON, or as plain text on a terminal."""

import json
import sys

from cli import parser
from client import Client
from errors import AppError


def emit(result, as_json, stream):
    if as_json or not stream.isatty():
        print(json.dumps(result, sort_keys=True), file=stream)
        return
    if isinstance(result, dict) and "posts" in result:
        posts = result["posts"]
        if not posts:
            print("No posts.")
            return
        for post in posts:
            title = post["title"] or post["kind"]
            print(f"{post['post_id']}  {post['sort_at']}  {title}")
            if post["body"]:
                print(f"  {post['body']}")
            for thumb in post.get("thumbnails") or []:
                print(f"  thumb {thumb['position']} {thumb['photo_id']} {thumb['sha256']} {thumb['size']}")
            if post["comment_count"] or post["reaction_counts"]:
                reactions = "".join(f", {kind} {n}" for kind, n in sorted(post["reaction_counts"].items()))
                print(f"  comments {post['comment_count']}{reactions}")
        if result.get("next_cursor"):
            print(f"next: {result['next_cursor']}")
        return
    if isinstance(result, dict):
        for key, value in result.items():
            if isinstance(value, (dict, list)):
                print(f"{key}: {json.dumps(value, sort_keys=True)}")
            else:
                print(f"{key}: {value}")
        return
    print(result, file=stream)


def main(argv=None):
    if argv is None:
        argv = sys.argv[1:]
    # `lastdb app run last-social last-social ...` passes the command name again.
    if argv[:1] == ["last-social"]:
        argv = argv[1:]
    args = parser().parse_args(argv)
    try:
        result = dispatch_args(args)
    except AppError as error:
        print(f"last-social: {' '.join(str(error).split())}", file=sys.stderr)
        return 1
    emit(result, args.json, sys.stdout)
    return 0


def dispatch_args(args):
    from commands import dispatch
    return dispatch(Client(), args)
