"""Album and photo commands for milestone M1. Not wired up in M0-C.

M1 adds, on top of records.create_record and the local feed:

- `post create --body-file`
- `album create --title --photo P1 --photo P2 --photo P3`
  The Photo key is the SHA-256 of the original bytes. A JPEG thumbnail of at
  most 64 KiB goes in inline_file. GPS is stripped from that thumbnail. The
  blob is uploaded before the Photo record. The command then writes Album,
  AlbumItem, and a Post of kind album.
- `photo open`
- a paginated feed that can show those thumbnails
- a phrase-restore proof on a fresh node

None of that runs in this milestone.
"""

from errors import AppError


def create_album(client, database, title, photos):
    raise AppError("album create arrives in M1")


def open_photo(client, database, photo_id):
    raise AppError("photo open arrives in M1")
