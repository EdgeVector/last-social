# Last Social

**A family and friends app. Posts, photos, albums, comments and reactions, shared with the people you choose.**

A [LastDB](https://lastdb.com) app. LastDB lets you build collaborative apps without running infrastructure.

[All apps](https://lastdb.com/apps) · [Install LastDB](https://lastdb.com/docs/install) · [Build an app](https://lastdb.com/developer)

Last Social is a family and friends app on [LastDB](https://github.com/EdgeVector/lastdb).
It is the feed: posts, photos, albums, comments, and reactions, shared with the
people you choose. The Family database and its `social/*` schemas come from
[People](https://github.com/EdgeVector/people) (`people db create family --setup last-social-v1`).
Last Social is a cross-namespace consumer of that data. It does not declare the
schemas, and it does not publish them.

This repository is the M1 Family database: a Python command that reads and
writes the seven social schemas on the app socket, including long posts,
albums, and thumbnails.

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

`lastdb-app.json` requests read and write on those schemas, and the
`databases` and `changes` extensions. It depends on People `^5.0.0`.

`album create` reads this node's public key from `GET /app/version` on the app
socket (`node_key`) and stores that key as `added_by`. The node app requests
no mailbox extension and signs, sends and opens no mailbox message. It runs no `lastdb`
contact command and reads no contact from the database list. A contact, the
signed key card one person gives another, is made by People:
`people contact --out FILE`.

## Run it locally

Use a LastDB that binds app API 6. Last Social uses a synchronous Python client generated from
the LastDB app contract at the pinned source in `lastdb-python-sdk.json`. It does not download a
client at runtime. Python 3.9 or later is required. Album thumbnails need
[Pillow](https://pypi.org/project/Pillow/) (`pip install pillow`). The published
LastDB binary is Apple silicon only
([lastdb #1985](https://github.com/EdgeVector/lastdb/issues/1985)). This repo's
CI checks the sources and runs the app on the development release. The
release lane needs a stable runtime with the matching app API.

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

People 5.0.0 or a later 5.x release that still ships `last-social-v1` is the
setup source. Creating the database runs on the owner socket, which is what
`lastdb dev exec owner` provides. `--accept-install` is the owner's consent
for that install, including read and write of the social schemas and the
`databases` and `changes` extensions. It does not
skip signature checks on a registry release. `lastdb dev install owner .` is
the shorter local grant registration; `lastdb app run` starts from the managed
checkout install above.

`lastdb dev up` starts a loopback relay and an owner node. No cloud account is
required.

### Commands

`post create` writes one `social/Post`. The hash is a UUID v7. `--kind`
defaults to `text`. `--body-file` reads a UTF-8 file of at most 32 KiB.

```sh
last-social post create --db family --body "A family post." [--title "Hello"] [--kind text]
last-social post create --db family --body-file LONG.txt
```

`album create` writes one photo per `--photo`, then the album, its items, and
a post of kind `album` whose `album_id` is that post's id. The Photo key is
the SHA-256 of the original bytes. A JPEG thumbnail of at most 64 KiB, with
GPS and other EXIF left out, is stored in `inline_file`. The original is
attached as the record file, so the node uploads that blob before it appends
the Photo record. The original file must sit outside the LastDB home.

```sh
last-social album create --db family --title "Porch" --photo P1.jpg --photo P2.jpg --photo P3.jpg
```

`photo open` reads the original from `file.local` and checks the bytes against
the Photo key. When this device has no local file, the command reports
`no app path for a cloud-only file`. Fetching a cloud-only original is a later
milestone.

```sh
last-social photo open PHOTO_ID --db family [--out original.jpg]
```

`feed` lists post keys and reads those records (`POST /app/read`). It also
reads the local changes feed (`POST /app/x/changes`) for this device's feed id.
That list is numbered on this device's author stream. A restore starts a new
stream, so the list does not contain posts the snapshot already held. Order
is `min(created_at, first_seen_at)`, newest first, 30 posts per page.
`--cursor` is the last post id of the previous page. An album post lists its
thumbnails in album order: `photo_id`, `position`, `sha256`, `media_type`, and
`size`. **Changed in 0.7.0:** the base64 bytes (`data`) are left out unless you
pass `--thumbnail-data`. Each post also has `comment_count` and
`reaction_counts`, a map from reaction kind to count. `first_seen_at` is
when this device first saw the post. The changes feed has no timestamp, so
the app stores that moment in its own data directory, under the database id.
A tie breaks by `post_id` descending. A `created_at` in the future does not
sort ahead of the moment this device saw the post.

```sh
last-social feed --db family
last-social feed --db family --cursor POST_ID
last-social feed --db family --thumbnail-data
```

`show` reads one record. Album items, comments, and reactions take `--range`.

```sh
last-social show social/Post POST_ID --db family
last-social show social/Reaction "social/Post:POST_ID" RANGE --db family --range RANGE
```

`record create` writes one record of any of the seven schemas. Album and photo
commands use the same writer and add the file attachments.

```sh
last-social record create social/Album --db family --key album-family --record '{"title":"Family",...}'
```

`comment add`, `comment list`, and `react` work on one post, with the same keys
the iPhone app reads: the hash is `social/Post:<post id>`, a comment's range is
a UUID v7, and a reaction's range is this node's key, so a new kind replaces
the old one. The kinds are `like`, `love`, `laugh`, `wow`, `sad`, and `care`.
In a database another node owns, the write is a proposal and the command
reports `"status": "pending"`; do not send it again.

```sh
last-social comment add POST_ID --db family --text "Lovely."
last-social comment list POST_ID --db family
last-social react POST_ID love --db family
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

**M0-C.** The command, the manifest, and a proof that writes one record of each
social schema and renders a feed, newest first.

**M1. A Family database.** `post create --body-file`. `album create` with the
Photo key as the SHA-256 of the original bytes, a JPEG thumbnail of at most
64 KiB in `inline_file` with GPS and EXIF left out, and the blob uploaded
before the Photo record. The command writes the Album, the AlbumItems, and a
Post of kind `album`. `photo open` uses `file.local`. The feed shows
thumbnails, 30 posts per page. A phrase-restore proof compares a fresh node
with the node that wrote the posts.

**M2, part A. An iPhone app on the simulator.** `ios/` is a SwiftUI app. "Set
up on this phone" opens a new in-process node through `lastdb_ffi`. It shows
the recovery phrase, confirms it, and creates Family and Friends from the
`last-social-v1` setup document in the app. It then posts one synthetic JPEG
through `putRecord`, with the SHA-256 of the original as the Photo key and a
thumbnail of at most 64 KiB with GPS and EXIF left out. `deviceId` mints the
device id, and the app marks `log-sync/device-id` excluded from backup. The
seed stays in the core. Swift sets `LASTDB_SUPPRESS_RECOVERY_PHRASE` before
open and does not read the identity file.

"Restore on this phone" calls `restoreFromRecoveryPhrase`.
The simulator workflow builds the SwiftUI app with the LastDB revision
in `ios/LASTDB_SHA`, signs it locally for the simulator, installs it and
launches it. Verify setup, restore, sharing and pairing independently before
distribution. Launch alone does not exercise those operations.

**M2, part B. Pair the phone with your node.** Run `lastdb pair qr` on
your node, then tap "Pair with my node" and scan the one-time code. Protect
it like your recovery phrase. The code expires, but a successful pairing
grants ongoing access. This phone stores the seed in its device-only
Keychain and syncs Family and Friends with its own device ID. An existing
temporary pairing cannot be converted into a permanent credential. Finish
that pairing on its original release before switching.

**Feed.** "Open Family and Friends" shows the posts of both databases with
their comments and reactions (like, love, laugh). A comment is a
`social/Comment` record and a reaction a `social/Reaction` record in the
post's own database, keyed by `social/Post:<post id>`; the reaction's range is
the reactor's node key, so each person has one. A member's comment or reaction
arrives as a proposal, and the owner's node accepts it with no prompt. The
owner deletes any comment with a swipe (`Node.deleteRecord`). Pull to refresh
runs one sync turn with `Node.syncChanged`: one `log.changed` request asks the
relay for the version of every database, the turn skips a database that did
not change (for up to five minutes), and the feed reloads only the databases
it names. A relay that does not serve `log.changed` syncs every database.

**TestFlight.** `.github/workflows/testflight.yml` runs after the iOS
simulator launch succeeds on a push to `main`. It builds the release
`aarch64-apple-ios` library (`LAST_SOCIAL_TARGET=device-release`), archives the
app with automatic, cloud-managed signing for the Edge Vector Foundation team,
and uploads it to TestFlight for internal testers (`ios/scripts/testflight.sh`).
The build number is the workflow run number. It runs on free GitHub macOS
runners.

It reads the App Store Connect API key from the repository secrets
`ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_PRIVATE_KEY` (the `.p8` text). When one
is missing, the job writes a notice and ends green without uploading. The team
id comes from the repository variable `APPLE_TEAM_ID`, or `AMF33YZX7Z`.

One-time setup in App Store Connect:

1. Create the app record for bundle id `com.edgevector.lastsocial`.
2. Create a Team API key with the Admin role. Cloud-managed signing needs it.
3. Add the three secrets to this repository.
4. Add an internal testing group with automatic distribution, and add
   yourself to it.

A manual run with `unsigned: true` archives without signing and uploads
nothing. It checks that the device build compiles and links.

**Sharing and invites.** "People and invites" shows your contact code (your
node key) as a QR code. Add a friend by scanning or pasting their code, then
invite them to Friends or Family. The objects follow People's
`last-social-mailbox-invites` spec (version 1): the invite is sealed to the
contact at their pairwise mailbox address, re-posted about once a day until it
is accepted or its 7 days run out, and read once by the friend's cursor. The
friend's acceptance goes to the response address. Your node then signs a
`submit` grant that lasts 7 days and posts the read link as join material at
the next slot; the friend's phone adds the database as `<name>-shared` and the
feed shows it. There is no revoke: the grant ends by itself. The friend's
comments and reactions are proposals that your node accepts with no prompt,
and you can delete them. The node does the signing, sealing and addressing
(`mailboxSeal`, `mailboxOpen`, `contactAddress`, `grant`, `shareLink`,
`acceptLink`); the app keeps the slot counter, the cursor and the invites in
one file. Local development uses the loopback mailbox at `/m/<address>`.
A joined database needs a version 2 share link.
