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
ALBUM = "social/Album"
ALBUM_ITEM = "social/AlbumItem"
PHOTO = "social/Photo"
POST = "social/Post"
COMMENT = "social/Comment"
REACTION = "social/Reaction"
# The kinds the manifest names. The phone app accepts the same six.
REACTION_KINDS = ("like", "love", "laugh", "wow", "sad", "care")
POST_KINDS = frozenset({"text", "photos", "album"})
# One local feed page. `feed --cursor` starts after the last post of the previous page.
FEED_LIMIT = 30
NAMESPACE = "social/"
