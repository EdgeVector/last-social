"""The seven social schemas this app reads and writes.

People installs them with `people db create family --setup last-social-v1`.
Last Social is a cross-namespace consumer. It does not declare the schemas.
"""

SCHEMAS = (
    "social/Album",
    "social/AlbumItem",
    "social/Photo",
    "social/Comment",
    "social/Post",
    "social/Reaction",
    "social/Member",
)
HASH_RANGE = frozenset({
    "social/AlbumItem",
    "social/Comment",
    "social/Reaction",
})
POST = "social/Post"
POST_KINDS = frozenset({"text", "photos", "album"})
# Newest posts on one local feed page. M1 adds a cursor on top of this bound.
FEED_LIMIT = 30
NAMESPACE = "social/"
