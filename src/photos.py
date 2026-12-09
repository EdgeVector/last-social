"""Original bytes and the JPEG thumbnail stored beside a photo.

The Photo key is the SHA-256 of the original file. Those bytes stay as they
are, including any GPS or camera EXIF. The thumbnail is a new JPEG of at most
64 KiB with that metadata left out. LastDB copies the thumbnail into the
record from a path outside the node home.
"""

from __future__ import annotations

import hashlib
import os
from pathlib import Path
import tempfile

from errors import AppError


THUMBNAIL_LIMIT = 64 * 1024
MEDIA_TYPES = {
    "JPEG": "image/jpeg",
    "PNG": "image/png",
    "GIF": "image/gif",
    "WEBP": "image/webp",
}


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def outside_home(path):
    """A regular file the node is allowed to link. Paths inside the home are refused."""
    file = Path(path).expanduser()
    try:
        file = file.resolve(strict=True)
    except OSError as error:
        raise AppError(f"could not read {path} ({error})") from error
    if not file.is_file():
        raise AppError(f"{path} is not a file")
    home = os.environ.get("LASTDB_HOME")
    if home:
        try:
            file.relative_to(Path(home).resolve())
        except ValueError:
            return file
        raise AppError("a photo must sit outside the LastDB home")
    return file


def load_image(path):
    try:
        from PIL import Image, ImageOps
    except ImportError as error:
        raise AppError("album create needs Pillow (`pip install pillow`)") from error
    file = outside_home(path)
    original = file.read_bytes()
    try:
        image = Image.open(file)
        image.load()
    except (OSError, ValueError) as error:
        raise AppError(f"could not read the photo {path} ({error})") from error
    media = MEDIA_TYPES.get(image.format or "")
    if media is None:
        raise AppError(f"{path} is not a JPEG, PNG, GIF, or WebP photo")
    oriented = ImageOps.exif_transpose(image)
    width, height = oriented.size
    if width < 1 or height < 1:
        raise AppError(f"{path} has no pixels")
    return {
        "path": file,
        "original": original,
        "sha256": sha256(original),
        "media_type": media,
        "width": width,
        "height": height,
        "image": oriented,
    }


def thumbnail_jpeg(image):
    """A JPEG of at most 64 KiB. EXIF, including GPS, is not copied."""
    rgb = image.convert("RGB")
    edge = min(max(rgb.size), 1280)
    quality = 85
    while True:
        copy = rgb.copy()
        copy.thumbnail((edge, edge))
        copy.info.pop("exif", None)
        encoded = tempfile.SpooledTemporaryFile()
        copy.save(encoded, format="JPEG", quality=quality, optimize=True)
        size = encoded.tell()
        if size <= THUMBNAIL_LIMIT and size > 0:
            encoded.seek(0)
            data = encoded.read()
            if data.startswith(b"\xff\xd8") and b"Exif\x00\x00" not in data:
                return data
            raise AppError("the thumbnail still carried EXIF")
        if quality > 40:
            quality -= 10
            continue
        if edge > 64:
            edge = max(64, edge // 2)
            quality = 75
            continue
        raise AppError("could not build a JPEG thumbnail of at most 64 KiB")


def write_thumbnail(image):
    """Write the thumbnail outside the node home and return its path and sha256."""
    data = thumbnail_jpeg(image)
    handle = tempfile.NamedTemporaryFile(prefix="last-social-thumb-", suffix=".jpg", delete=False)
    try:
        handle.write(data)
        handle.flush()
        os.chmod(handle.name, 0o600)
    finally:
        handle.close()
    return Path(handle.name), sha256(data), len(data)
