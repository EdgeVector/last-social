# Last Social

Last Social is a family and friends app on [LastDB](https://github.com/EdgeVector/lastdb).
It is the feed: posts, photos, albums, comments, and reactions, shared with the
people you choose. The Family database and its `social/*` schemas come from
[People](https://github.com/EdgeVector/people) (`people db create family --setup last-social-v1`).
Last Social is a cross-namespace consumer of that data. It does not declare the
schemas, and it does not publish them.

This repository is the M0-C skeleton: a Python command that reads and writes
the seven social schemas on the app socket.

## Principles

- Data lives on the owner's own LastDB node. There is no central Last Social server holding it.
- Sharing is a grant plus the node's signed cloud log, carried by the relay.
- Devices pair. They do not log into an account.
- The app talks only to the app socket the launcher gives it (`LASTDB_SOCKET_PATH`). It does not open the owner socket.
- Installing Last Social asks the owner to consent to read and write the `social/*` schemas. That consent path stays as LastDB defines it.

## Schemas

People installs these seven schemas in namespace `social`. The manifest lists the same definitions so the install grant pins them. The names stay `social/*`. Last Social does not own that namespace, and it does not publish a registry entry.

| Schema | What a record is |
| --- | --- |
| `social/Album` | An album |
| `social/AlbumItem` | One photo placed in an album |
| `social/Photo` | One photo, keyed by the content hash |
| `social/Comment` | A comment on a record |
| `social/Post` | A post: `text`, `photos`, or `album` |
| `social/Reaction` | One person's reaction |
| `social/Member` | A member of the family database |

`lastdb-app.json` requests read and write on those schemas, and the `databases`
and `changes` extensions. It depends on People `^1.2.0`. There is no mailbox
in this version.

## Run it locally

Use a released LastDB on an Apple silicon Mac, and Python 3. Released LastDB
builds are Apple silicon only ([lastdb #1985](https://github.com/EdgeVector/lastdb/issues/1985)).
The command itself is Python and uses the app socket, so the same steps apply
on Linux once a node is available. This repo's CI runs the node proof on macOS
and checks the sources on Ubuntu.

From this checkout:

```sh
lastdb dev up
lastdb dev exec owner -- lastdb app install --from-checkout /path/to/people --accept-install
lastdb dev exec owner -- python3 -B /path/to/people/src/people \
  --json db create family --setup last-social-v1
lastdb dev exec owner -- lastdb app install --from-checkout . --accept-install
lastdb dev exec owner -- lastdb --db family app run last-social \
  last-social post create --db family --title "Hello" --body "A family post."
lastdb dev exec owner -- lastdb --db family app run last-social \
  last-social feed --db family
```

People 1.2.0 or a later 1.x release that still ships `last-social-v1` is the
setup source. Creating the database runs on the owner socket, which is what
`lastdb dev exec owner` provides. `--accept-install` is the owner's consent
for that install, including read and write of the social schemas. It does not
skip signature checks on a registry release. `lastdb dev install owner .` is
the shorter local grant registration; `lastdb app run` starts from the managed
checkout install above.

`lastdb dev up` starts a loopback relay and an owner node. No cloud account is
required.

### Commands

`post create` writes one `social/Post`. The hash is a UUID v7. `--kind`
defaults to `text`.

```sh
last-social post create --db family --body "A family post." [--title "Hello"] [--kind text]
```

`feed` reads the local changes feed (`POST /v1/x/changes`), then the post
records (`POST /v1/read`). Order is `min(created_at, first_seen_at)`, newest
first, at most 30. `first_seen_at` is when this device first saw the post.
The changes feed has no timestamp, so the app stores that moment in its own
data directory, under the database id. A tie breaks by `post_id` descending. A `created_at` in the
future does not sort ahead of the moment this device saw the post.

```sh
last-social feed --db family
```

`show` reads one record. Album items, comments, and reactions take `--range`.

```sh
last-social show social/Post POST_ID --db family
last-social show social/Reaction "social/Post:POST_ID" RANGE --db family --range RANGE
```

`record create` writes one record of any of the seven schemas. Album and photo
commands arrive in M1 and will use this writer.

```sh
last-social record create social/Album --db family --key album-family --record '{"title":"Family",...}'
```

`check` confirms the app socket offers `databases` and `changes`. The installer runs it.

Add `--json` for one JSON object. Piped output is JSON either way.

Launch with the database bound to the app socket:

```sh
lastdb --db family app run last-social last-social feed --db family
```

`lastdb dev exec --as-app last-social owner -- last-social feed --db family`
uses the shared app socket instead. Prefer `app run` with `--db family`.

## Milestone roadmap

**M0-C, this skeleton.** The command, the manifest, and a CI proof that writes
one record of each social schema and renders a two-post feed, newest first.

**M1. A Mac Family database.** `post create --body-file`. `album create --title --photo P1 --photo P2 --photo P3`:
the Photo key is the SHA-256 of the original bytes, a JPEG thumbnail of at
most 64 KiB goes in `inline_file` with GPS removed, and the blob is uploaded
before the Photo record. The command writes the Album, the AlbumItems, and a
Post of kind `album`. `photo open`. A paginated feed that can show thumbnails.
A phrase-restore proof on a fresh node. The seams for this are `src/albums.py`
and the `body_file` argument of `create_post`. They are not commands yet.

**Later. An iPhone shard client.** QR pairing, built on LastDB's embedded core
and `lastdb_ffi`. The phone holds its own shard. It pairs with a device. It
does not log into an account.

Mailbox invites are a later milestone. People documents that design. This
version does not ask for the mailbox extension.
