"""Create an album and open one original photo.

`album create` hashes each original, writes a JPEG thumbnail of at most 64 KiB,
and sends that thumbnail as inline_file. A Photo already stored at that hash is
reused, so a second album can include it. The original goes out as the record
file on the same Photo create. LastDB uploads that blob before it appends the
record, which is what the relay requires. Album, AlbumItem, and the album Post
are written after every Photo create has been applied, in one `write` request,
so they commit all or nothing.

GPS and other EXIF stay out of the thumbnail and out of the Photo record.
`photo open` reads the original through file.local. A cloud-only file has no
app path in this milestone.
"""

from __future__ import annotations

import base64
import os
from pathlib import Path

from errors import AppError
from photos import load_image, sha256, write_thumbnail
from posts import now, uuid7
from records import create_mutation, create_record, read_point, read_points, read_range
from schemas import ALBUM, ALBUM_ITEM, PHOTO, POST


CLOUD_ONLY = "no app path for a cloud-only file"
PHOTO_CAP = 48


def node_key(client):
    key = client.node_public_key()
    if not isinstance(key, str) or len(key) != 64:
        raise AppError("LastDB did not return this node's public key")
    return key


def create_album(client, database, title, photos, description=""):
    if not isinstance(title, str) or not title.strip() or len(title) > 512:
        raise AppError("an album needs a title of at most 512 characters")
    if not isinstance(description, str) or len(description) > 4096:
        raise AppError("a description is at most 4096 characters")
    if not photos:
        raise AppError("album create needs at least one --photo")
    if len(photos) > PHOTO_CAP:
        raise AppError(f"an album holds at most {PHOTO_CAP} photos")
    loaded = [load_image(path) for path in photos]
    seen = set()
    for photo in loaded:
        if photo["sha256"] in seen:
            raise AppError("a photo can appear once in an album")
        seen.add(photo["sha256"])
    added_by = node_key(client)
    when = now()
    post_id = uuid7()
    stored = []
    # The Photo key is the content hash, so a second album, or a retry after a
    # partial create, finds the record and does not create it again.
    found = read_points(client, database, PHOTO, [{"hash": photo["sha256"]} for photo in loaded])
    for position, (photo, existing) in enumerate(zip(loaded, found), start=1):
        if existing is not None:
            thumb = thumbnail_fields(existing.get("inline_file"), photo["sha256"], position)
            stored.append({
                "photo_id": photo["sha256"],
                "position": position,
                "revision": existing["revision"],
                "thumbnail_sha256": thumb["sha256"],
                "thumbnail_bytes": thumb["size"],
                "reused": True,
            })
            continue
        thumb_path, thumb_sha, thumb_size = write_thumbnail(photo["image"])
        try:
            record = {
                "photo_taken_at": when,
                "photo_caption": "",
                "image_width_pixels": photo["width"],
                "image_height_pixels": photo["height"],
                "file_media_type": photo["media_type"],
                "file_size_bytes": len(photo["original"]),
                "camera_make": "",
                "camera_model": "",
            }
            created = create_record(
                client, database, PHOTO, photo["sha256"], None, record,
                file={
                    "path": str(photo["path"]),
                    "name": photo["path"].name,
                    "media_type": photo["media_type"],
                },
                inline_file={
                    "path": str(thumb_path),
                    "name": "thumb.jpg",
                    "media_type": "image/jpeg",
                },
            )
        finally:
            thumb_path.unlink(missing_ok=True)
        stored.append({
            "photo_id": photo["sha256"],
            "position": position,
            "revision": created["revision"],
            "thumbnail_sha256": thumb_sha,
            "thumbnail_bytes": thumb_size,
            "reused": False,
        })
    mutations = [create_mutation(ALBUM, post_id, None, {
        "title": title.strip(),
        "description": description,
        "cover_photo_id": stored[0]["photo_id"],
        "created_at": when,
    })]
    for photo in stored:
        mutations.append(create_mutation(ALBUM_ITEM, post_id, photo["photo_id"], {
            "photo_id": photo["photo_id"],
            "added_by": added_by,
            "position": photo["position"],
        }))
    mutations.append(create_mutation(POST, post_id, None, {
        "title": title.strip(),
        "body": description,
        "kind": "album",
        "album_id": post_id,
        "created_at": when,
        "updated_at": when,
    }))
    revisions = client.write(database, mutations)
    if len(revisions) != len(mutations):
        raise AppError("LastDB returned an incomplete write reply")
    return {
        "post_id": post_id,
        "album_id": post_id,
        "revision": revisions[-1],
        "created_at": when,
        "photos": stored,
    }


def open_photo(client, database, photo_id, out=None):
    if not isinstance(photo_id, str) or len(photo_id) != 64:
        raise AppError("photo open names a photo by its SHA-256")
    row = read_point(client, database, PHOTO, {"hash": photo_id}, file=True)
    info = row.get("file") if isinstance(row, dict) else None
    local = info.get("local") if isinstance(info, dict) else None
    if not isinstance(local, str) or not local:
        raise AppError(CLOUD_ONLY)
    path = Path(local)
    try:
        data = path.read_bytes()
    except OSError as error:
        raise AppError(f"could not read the local photo ({error})") from error
    digest = sha256(data)
    if digest != photo_id:
        raise AppError("the local file does not match the photo key")
    if out is not None:
        destination = Path(out)
        try:
            destination.write_bytes(data)
            os.chmod(destination, 0o600)
        except OSError as error:
            raise AppError(f"could not write {out} ({error})") from error
    media = ""
    if isinstance(info, dict) and isinstance(info.get("media_type"), str):
        media = info["media_type"]
    return {
        "photo_id": photo_id,
        "sha256": digest,
        "local": local,
        "size": len(data),
        "media_type": media,
    }


def feed_thumbnails(client, database, album_id, *, data=False):
    """Ordered thumbnails for one album, from each Photo's inline_file.

    The base64 bytes are checked against the record either way. They are
    returned only when `data` is true.
    """
    rows = read_range(client, database, ALBUM_ITEM, album_id)
    items = []
    for row in rows:
        record = row.get("record") if isinstance(row, dict) else None
        if not isinstance(record, dict):
            continue
        photo_id = record.get("photo_id")
        position = record.get("position")
        if not isinstance(photo_id, str) or not isinstance(position, int):
            raise AppError("an album item is missing its photo or position")
        items.append((position, photo_id))
    items.sort()
    thumbnails = []
    rows = read_points(client, database, PHOTO, [{"hash": photo_id} for _position, photo_id in items])
    for (position, photo_id), row in zip(items, rows):
        if row is None:
            raise AppError(f"no {PHOTO} record at that key")
        thumbnail = thumbnail_fields(row.get("inline_file"), photo_id, position)
        if not data:
            del thumbnail["data"]
        thumbnails.append(thumbnail)
    return thumbnails


def thumbnail_fields(inline, photo_id, position):
    if not isinstance(inline, dict):
        raise AppError(f"photo {photo_id} has no thumbnail")
    data = inline.get("data")
    digest = inline.get("blob_id")
    size = inline.get("size")
    media = inline.get("media_type") or ""
    if not isinstance(data, str) or not isinstance(digest, str) or not isinstance(size, int):
        raise AppError(f"photo {photo_id} has no thumbnail")
    try:
        raw = base64.b64decode(data, validate=True)
    except ValueError as error:
        raise AppError(f"photo {photo_id} has a thumbnail that is not base64") from error
    if len(raw) != size or size > 64 * 1024 or sha256(raw) != digest:
        raise AppError(f"photo {photo_id} has a thumbnail that does not match its record")
    return {
        "photo_id": photo_id,
        "position": position,
        "sha256": digest,
        "media_type": media,
        "size": size,
        "data": data,
    }
